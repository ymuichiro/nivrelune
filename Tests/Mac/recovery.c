// Hardware-free test double. Only the streaming child of this fixture can be killed.
#include "recovery.h"
#include "Fixture.h"
#include <libproc.h>
#include <mach/mach_time.h>
#include <math.h>
#include <signal.h>
#include <stdbool.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <time.h>

enum { frames = 384, hop = 128 };
static NLEngine *current, *reference;
static int32_t target(void) { return nl_target_blocks(48000,frames,frames,3); }
NLDevices *nl_devices(void) { return calloc(1,1); }
void nl_free_devices(NLDevices *d) { free(d); }
int32_t nl_count(const NLDevices *d) { return d!=NULL; }
const char *nl_uid(const NLDevices *d,int32_t i) { return "fixture"; }
const char *nl_name(const NLDevices *d,int32_t i) { return "Fixture"; }
int32_t nl_has_driver(const NLDevices *d) { return 1; }
int32_t nl_open(NLEngine *e,const char *uid,int32_t muted) {
    if(current || muted || !(reference=nl_create("/unused"))) return 1;
    current=e;
    nl_test_configure(reference,target());
    nl_test_configure(e,target());
    return 0;
}
int32_t nl_check_devices(NLEngine *e) { return 0; }
void nl_swift_close_hardware(void *owner) {}
void nl_test_closed(NLEngine *e) {
    if(e==current) { current=NULL; nl_destroy(reference); reference=NULL; }
}
int32_t recovery_mode(void) { return current ? nl_stats(current).mode : -99; }
int32_t recovery_selected_mlx(void) { return current && nl_using_mlx(current); }
static pid_t child(void) {
    pid_t ids[2]={0};
    if(proc_listchildpids(getpid(),ids,sizeof(ids))<=0 || ids[0]<=1 || ids[1]) return -1;
    return ids[0];
}
int32_t recovery_backend(void) {
    char path[PROC_PIDPATHINFO_MAXSIZE]={0};
    pid_t pid=child();
    if(!current || pid<=1 || proc_pidpath(pid,path,sizeof(path))<=0) return -1;
    char *name=strrchr(path,'/');
    int mlx=nl_using_mlx(current);
    return name && !strcmp(name+1,mlx?"NivreluneWorkerMLX":"NivreluneWorker") ? mlx : -1;
}
int32_t recovery_kill_child(void) {
    pid_t pid=child();
    if(recovery_mode()!=3 || pid<=1 || recovery_backend()<0) return -1;
    return kill(pid,SIGKILL);
}
int32_t recovery_step(void) {
    if(!current) return -1;
    static unsigned index;
    float dry[frames],wet[frames];
    float value=.05f+((index++*37)%251)*.0003f;
    for(int i=0;i<frames;i++) dry[i]=value;
    nl_test_ingest(reference,dry,frames);
    nl_test_ingest(current,dry,frames);
    nl_test_play(reference,dry,frames);
    nl_test_play(current,wet,frames);
    int same=1;
    for(int i=0;i<frames;i++) {
        if(!isfinite(wet[i]) || !isfinite(dry[i])) return -1;
        if(fabsf(wet[i]-dry[i])>=.0001f) same=0;
    }
    return nl_stats(current).missing ? -1 : same;
}
static double dbfs(const float *out,double from,double to) {
    int start=(int)llround(from*48000)+(target()-1)*frames;
    int end=(int)llround(to*48000)+(target()-1)*frames;
    double sum=0;
    for(int i=start;i<end;i++) sum+=out[i]*out[i];
    return 10*log10(fmax(1e-16,sum/(end-start)));
}
int32_t recovery_quality(const float *samples,int32_t count,RecoveryQuality *r) {
    if(!samples || count!=224160 || !r || recovery_mode()!=3) return -1;
    NLStats initial=nl_stats(current);
    uint64_t generation=nl_test_generation(current);
    const int blocks=count/hop, warmup=252;
    float *dry=calloc(2*blocks*frames,sizeof(float));
    if(!dry) return -1;
    float *wet=dry+blocks*frames;
    int status=-2;
    int b=-warmup;
    for(;b<blocks;b++) {
        float input[frames]={0},tmp[frames];
        if(b>=0) for(int i=0;i<frames;i++) {
            float value=samples[b*hop+i/3];
            if(!isfinite(value) || fabsf(value)>1) goto done;
            input[i]=value;
        }
        nl_test_ingest(reference,input,frames);
        nl_test_ingest(current,input,frames);
        int submitted=b+warmup+1;
        if(submitted%3==0) {
            uint64_t end=clock_gettime_nsec_np(CLOCK_MONOTONIC)+4000000000ULL;
            while(nl_stats(current).measured<initial.measured+submitted) {
                if(recovery_mode()!=3 || clock_gettime_nsec_np(CLOCK_MONOTONIC)>=end) goto done;
                usleep(200);
            }
        }
        float *a=b<0 ? tmp : dry+b*frames;
        nl_test_play(reference,a,frames);
        for(int i=0;i<frames;i++) if(!isfinite(a[i])) goto done;
        float *z=b<0 ? tmp : wet+b*frames;
        nl_test_play(current,z,frames);
        for(int i=0;i<frames;i++) if(!isfinite(z[i])) goto done;
        NLStats s=nl_stats(current);
        if(s.mode!=3 || s.missing || s.inputFailed || s.overdue!=initial.overdue ||
           s.earlyFades!=initial.earlyFades || s.inputErrors!=initial.inputErrors ||
           nl_stats(reference).missing || nl_test_generation(current)!=generation) goto done;
    }
    *r=(RecoveryQuality){dbfs(dry,.25,.5),dbfs(wet,.25,.5),dbfs(dry,11,12),dbfs(wet,11,12),
                        blocks,nl_stats(current).measured-initial.measured};
    if(r->measured>=(blocks+warmup)/3*3)
        status=fabs(r->targetBefore-r->targetAfter)<6 && r->otherBefore-r->otherAfter>20;
done:
    if(status<0) {
        NLStats s=nl_stats(current);
        fprintf(stderr,"replay block=%d mode=%d measured=%llu initial=%llu missing=%llu reference=%llu overdue=%llu/%llu early=%llu/%llu input=%llu/%llu generation=%llu/%llu\n",
          b,s.mode,s.measured,initial.measured,s.missing,nl_stats(reference).missing,s.overdue,initial.overdue,
          s.earlyFades,initial.earlyFades,s.inputErrors,initial.inputErrors,nl_test_generation(current),generation);
    }
    free(dry);
    return status;
}
