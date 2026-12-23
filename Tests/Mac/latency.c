// Deterministic PCM through the actual engine and in-process Core Audio driver.
#include "Fixture.h"
#include <CoreFoundation/CoreFoundation.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <CoreAudio/AudioServerPlugIn.h>
#include <libproc.h>
#include <math.h>
#include <mach/mach_time.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/resource.h>

enum { frames=384, hop=128, callSamples=224160 };
extern void *NivreluneFactory(CFAllocatorRef,CFUUIDRef);
void nl_test_closed(NLEngine *e) {}
void nl_swift_close_hardware(void *owner) {}
static void require(bool ok,const char *why) {
    if(!ok) { fprintf(stderr,"FAIL %s\n",why); exit(1); }
}
static uint64_t micros(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC)/1000; }
static int target(void) { return nl_target_blocks(48000,frames,frames,NL_BATCH); }
static float *buffer(size_t n) {
    float *data=calloc(n,sizeof(float));
    require(data!=NULL,"allocation");
    return data;
}
static float *readWave(const char *file,int count) {
    FILE *f=fopen(file,"rb");
    require(f && !fseek(f,44,SEEK_SET),"fixture header");
    float *data=buffer(count);
    for(int i=0;i<count;i++) {
        int16_t pcm=0;
        require(fread(&pcm,2,1,f)==1,"short PCM");
        data[i]=pcm/32768.f;
    }
    fclose(f);
    return data;
}
static double measure(const float *raw,const float *wet,int n) {
    enum { width=64*48, lag=200*48, stride=6 };
    unsigned bins[lag/stride+1]={0},matches=0,windows=0;
    for(int start=24000;start+width+lag<n;start+=40*48) {
        double norm=0;
        for(int i=0;i<width;i+=stride) norm+=raw[start+i]*raw[start+i];
        if(norm<1e-5) continue;
        windows++;
        double best=0;
        int peak=0;
        for(int d=0;d<=lag;d+=stride) {
            double dot=0,other=0;
            for(int i=0;i<width;i+=stride) {
                double y=wet[start+i+d];
                dot+=raw[start+i]*y;
                other+=y*y;
            }
            double corr=fabs(dot)/sqrt(fmax(1e-16,norm*other));
            if(corr>best) { best=corr; peak=d; }
        }
        if(best>=0.35) { bins[peak/stride]++; matches++; }
    }
    if(windows<50 || matches*10<windows*7) return -1;
    unsigned cumulative=0;
    for(int i=0;i<=lag/stride;i++) {
        cumulative+=bins[i];
        if(cumulative*100>=matches*95) {
            double delay=i*stride/48.;
            printf("matched=%u/%u p95_added_ms=%.3f\n",matches,windows,delay);
            return delay;
        }
    }
    return -1;
}
static void selfTest(void) {
    enum { n=144000, shift=80*48 };
    float *x=buffer(n),*y=buffer(n);
    uint32_t state=1;
    for(int i=0;i<n;i++) {state=state*1664525+1013904223; x[i]=(state>>12)/524288.f-1;}
    require(measure(x,y,n)<0,"accepted silence");
    memcpy(y+shift,x,(n-shift)*sizeof(float));
    require(measure(x,y,n)==80,"delay estimator");
    free(x);free(y);
    puts("PASS delay estimator and silence");
}
typedef struct {
    AudioServerPlugInDriverRef d;
    AudioServerPlugInHostInterface host;
    AudioServerPlugInClientInfo clients[2];
} Fixture;
static void startDriver(Fixture *f) {
    f->d=NivreluneFactory(NULL,kAudioServerPlugInTypeUUID);
    AudioServerPlugInDriverRef d=f->d;
    require(d && *d && !(*d)->Initialize(d,&f->host),"HAL initialization");
    f->clients[0]=(AudioServerPlugInClientInfo){41,getpid(),1,CFSTR("jp.nivrelune.app")};
    f->clients[1]=(AudioServerPlugInClientInfo){42,getpid(),1,CFSTR("jp.nivrelune.test.reader")};
    for(int i=0;i<2;i++) require(!(*d)->AddDeviceClient(d,2,&f->clients[i]) &&
        !(*d)->StartIO(d,2,f->clients[i].mClientID),"HAL start");
}
static void stopDriver(Fixture *f) {
    AudioServerPlugInDriverRef d=f->d;
    for(int i=0;i<2;i++) {
        require(!(*d)->StopIO(d,2,f->clients[i].mClientID),"HAL stop");
        require(!(*d)->RemoveDeviceClient(d,2,&f->clients[i]),"HAL client removal");
    }
    (*d)->Release(d);
}
static void pass(Fixture *f,int offset,float *sent,float *received) {
    AudioServerPlugInIOCycleInfo io={0};
    io.mOutputTime.mFlags=io.mInputTime.mFlags=kAudioTimeStampSampleTimeValid;
    io.mInputTime.mSampleTime=offset;
    io.mOutputTime.mSampleTime=offset+2*frames;
    AudioServerPlugInDriverRef d=f->d;
    for(int i=0;i<2;i++) {
        UInt32 client=f->clients[i].mClientID;
        UInt32 op=i?kAudioServerPlugInIOOperationReadInput:kAudioServerPlugInIOOperationProcessOutput;
        require(!(*d)->BeginIOOperation(d,2,client,op,frames,&io) &&
            !(*d)->DoIOOperation(d,2,i?3:4,client,op,frames,&io,i?received:sent,NULL) &&
            !(*d)->EndIOOperation(d,2,client,op,frames,&io),"HAL I/O");
    }
}
typedef struct {
    pid_t pid;
    uint64_t started,firstCpu,lastCpu,firstTime,lastTime,rss,footprint;
    unsigned count;
} Process;
static void sample(Process *p) {
    struct rusage_info_v0 u={0};
    require(!proc_pid_rusage(p->pid,RUSAGE_INFO_V0,(rusage_info_t*)&u) &&
        !u.ri_proc_exit_abstime && u.ri_resident_size && u.ri_phys_footprint,"process snapshot");
    uint64_t cpu=u.ri_user_time+u.ri_system_time;
    p->lastTime=micros();
    if(!p->count++) { p->started=u.ri_proc_start_abstime;p->firstCpu=cpu;p->firstTime=p->lastTime; }
    require(p->started==u.ri_proc_start_abstime && cpu>=p->lastCpu,"process changed");
    p->lastCpu=cpu;
    if(p->rss<u.ri_resident_size) p->rss=u.ri_resident_size;
    if(p->footprint<u.ri_phys_footprint) p->footprint=u.ri_phys_footprint;
}
static void report(Process p,const char *name) {
    mach_timebase_info_data_t tb;
    require(p.count>=2 && p.lastTime>p.firstTime && !mach_timebase_info(&tb),"process duration");
    double wall=(p.lastTime-p.firstTime)/1e6,cpu=(p.lastCpu-p.firstCpu)*(double)tb.numer/tb.denom/1e9;
    printf("process=%s samples=%u wall_s=%.3f cpu_s=%.3f cpu_pct_one_core=%.2f peak_rss_mib=%.2f peak_footprint_mib=%.2f\n",
        name,p.count,wall,cpu,cpu*100/wall,p.rss/1048576.,p.footprint/1048576.);
}
static NLEngine *make(const char *path,const float *voice,bool mlx) {
    NLEngine *e=nl_create(path);
    require(e,"create engine");
    nl_test_configure(e,target());
    if(voice) {
        nl_use_mlx(e,mlx);
        if(mlx) require(nl_mlx_available(e),"MLX worker unavailable");
        int32_t n=0;
        uint8_t *profile=nl_enroll(path,voice,48000,&n);
        require(profile && n>0,"enrollment");
        nl_separate(e,profile,n);
        nl_free_profile(profile,n);
        uint64_t end=micros()+16000000;
        while(nl_stats(e).mode==1 && micros()<end) usleep(2000);
        require(nl_stats(e).mode==2,"worker startup");
        require(nl_using_mlx(e)==mlx,"unexpected separation backend");
    }
    return e;
}
static NLStats replay(NLEngine *e,const float *source,int samples,float *dest,int blocks,bool paced,bool perf) {
    Fixture f={0};
    startDriver(&f);
    bool separate=e && nl_stats(e).mode==2;
    Process host={.pid=getpid()},worker={0};
    if(perf && separate) {
        pid_t children[2]={0};
        require(proc_listchildpids(getpid(),children,sizeof(children))>0 && children[0]>1 && !children[1],"worker count");
        worker.pid=children[0];
    }
    uint64_t start=micros(),worst=0;
    bool diagnosed=false;
    for(int b=0;b<blocks+perf;b++) {
        uint64_t due=start+(uint64_t)b*8000,wake_late=0,ingest_late=0,play_late=0;
        if(paced && e) {
            uint64_t now=micros();
            if(now<due) usleep((useconds_t)(due-now));
            now=micros();
            if(now>due) wake_late=now-due;
            if(wake_late>worst) worst=wake_late;
        }
        if(perf && b>=250 && b%125==0) {sample(&host); if(separate) sample(&worker);}
        if(b==blocks) break;
        float data[frames],received[frames];
        for(int j=0;j<frames;j++) data[j]=source[((b*frames+j)/3)%samples];
        if(e) {
            if(perf) {
                uint64_t now=micros();
                if(now>due) ingest_late=now-due;
            }
            nl_test_ingest(e,data,frames);
            int submitted=b+1;
            if(separate && !paced && submitted>3 && (submitted-3)%NL_BATCH==0) {
                uint64_t end=micros()+4000000;
                while(nl_stats(e).measured<(uint64_t)(submitted-3)) {
                    require(micros()<end && nl_stats(e).mode>=2,"offline worker stalled");
                    usleep(200);
                }
            }
            if(perf) {
                uint64_t now=micros();
                if(now>due) play_late=now-due;
            }
            nl_test_play(e,data,frames);
            if(separate) {
                NLStats state=nl_stats(e);
                if(perf && (state.mode<2 || (!diagnosed &&
                    (state.inputFailed || state.missing || state.overdue || state.earlyFades)))) {
                    fprintf(stderr,"DIAGNOSTIC block=%d elapsed_s=%.3f mode=%d early_fades=%llu missing=%llu overdue=%llu input_failed=%d wake_late_us=%llu ingest_late_us=%llu play_late_us=%llu\n",
                        b,b*.008,state.mode,state.earlyFades,state.missing,state.overdue,state.inputFailed,wake_late,ingest_late,play_late);
                    diagnosed=true;
                }
                require(state.mode>=2,"stream interrupted");
            }
        }
        pass(&f,b*frames,data,dest?dest+b*frames:received);
    }
    stopDriver(&f);
    NLStats stats={0};
    if(e) stats=nl_stats(e);
    if(perf) {
        report(host,"audio_harness");
        if(separate) report(worker,"worker");
        uint64_t count=0;
        int p99=0,max=0;
        for(int i=0;i<=1000;i++) {
            uint64_t n=nl_test_histogram(e,i);
            if(n) max=i;
            count+=n;
            if(!p99 && stats.measured && count*100>=stats.measured*99) p99=i;
        }
        printf("ipc_p95_us=%llu ipc_p99_us=%d ipc_max_us=%d max_schedule_lateness_us=%llu\n",
            stats.p95Micros,p99*1000,max*1000,worst);
        require(stats.inputs==blocks && stats.outputs==blocks &&
            (separate?stats.measured>=blocks-12:!stats.measured),"incomplete paced stream");
    }
    if(e) require(!stats.inputFailed && !stats.missing && !stats.overdue && !stats.earlyFades &&
        stats.mode==(separate?3:0),"invalid playout");
    return stats;
}
static double dbfs(const float *data,double from,double to) {
    int start=(int)llround(from*48000),end=(int)llround(to*48000);
    double sum=0;
    for(int i=start;i<end;i++) sum+=data[i]*data[i];
    return 10*log10(fmax(1e-16,sum/(end-start)));
}
int main(int argc,char **argv) {
    if(argc==2 && !strcmp(argv[1],"--self-test")) {selfTest();return 0;}
    require(argc>=3,"expected worker and voice");
    float *voice=readWave(argv[2],48000);
    bool separatePerf=(argc==6 || argc==7) && !strcmp(argv[3],"--performance-separate");
    bool perf=separatePerf || (argc==6 && !strcmp(argv[3],"--performance-bypass"));
    bool mlx=argc==7 && !strcmp(argv[6],"mlx");
    if(argc==7) require(separatePerf && (mlx || !strcmp(argv[6],"cpu")),"performance backend");
    bool file=argc==5 && !strcmp(argv[3],"--file-mix");
    bool clocked=argc==4 && !strcmp(argv[3],"--sample-clock");
    require(perf || file || clocked || argc==3,"arguments");
    float *mix=(perf||file)?readWave(argv[4],callSamples):voice;
    int rc=0;
    if(perf) {
        int seconds=atoi(argv[5]);
        require(seconds>=1 && seconds<=1800,"measurement duration");
        NLEngine *e=make(argv[1],separatePerf?voice:NULL,mlx);
        if(argc==7) {
            printf("backend=%s\n",nl_using_mlx(e)?"mlx":"cpu");
            fflush(stdout);
        }
        replay(e,mix,callSamples,NULL,(seconds+2)*125,true,true);
        if(separatePerf) require(nl_using_mlx(e)==mlx,"separation backend changed");
        nl_destroy(e);
    } else {
        int blocks=file?callSamples/hop:750;
        int samples=file?callSamples:48000;
        float *dry=buffer(blocks*frames),*wet=buffer(blocks*frames);
        NLEngine *bypass=file?make(argv[1],NULL,false):NULL;
        replay(bypass,mix,samples,dry,blocks,false,false);
        if(bypass) nl_destroy(bypass);
        NLEngine *e=make(argv[1],voice,false);
        NLStats s=replay(e,mix,samples,wet,blocks,!file&&!clocked,false);
        nl_destroy(e);
        if(file) {
            require(s.measured==(blocks-3)/NL_BATCH*NL_BATCH,"file response count");
            double t=(target()+1)*frames/48000.;
            double a=dbfs(dry,.25+t,.5+t),b=dbfs(wet,.25+t,.5+t);
            double c=dbfs(dry,11+t,12+t),d=dbfs(wet,11+t,12+t);
            printf("target %.2f -> %.2f dBFS; other %.2f -> %.2f dBFS\n",a,b,c,d);
            require(fabs(a-b)<6 && c-d>20,"file quality");
            puts("PASS in-process HAL and file playout");
        } else {
            require(s.measured>=700,"insufficient responses");
            double delay=measure(dry,wet,blocks*frames);
            require(delay>=0,"insufficient speech matches");
            if(delay>50.) {puts("ABOVE_TARGET additional delay exceeds 50 ms"); rc=3;}
        }
        free(dry);free(wet);
    }
    if(mix!=voice) free(mix);
    free(voice);
    return rc;
}
