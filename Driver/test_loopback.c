#include "../Core/include/audio.h"
#include <assert.h>
#include <math.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

enum { capacity = 32768, blockSize = 128 };
typedef float Block[blockSize];
static NLRustLoopback *loop;
static const uint32_t writer = 27;
static Block positive, negative, silence;
static atomic_bool started = false;

static void receive(int64_t frame, uint64_t now, Block block) {
    for (size_t i = 0; i < blockSize; ++i) block[i] = -1.0f;
    nl_loopback_read(loop, frame, block, blockSize, now, 250);
}
static void expect(int64_t frame, uint64_t now, const Block expected) {
    Block block;
    receive(frame, now, block);
    assert(!memcmp(block, expected, sizeof block));
}
static void write_block(uint32_t client, int64_t frame, const Block block, uint64_t now) {
    nl_loopback_write(loop, client, frame, block, blockSize, now);
}
static void *producer(void *unused) {
    (void)unused;
    atomic_store(&started, true);
    for (int i = 0; i < 40000; ++i) {
        write_block(writer, 0, positive, 100);
        write_block(writer, capacity, negative, 100);
    }
    return NULL;
}

int main(void) {
    loop = nl_loopback_create();
    assert(loop);
    for (size_t i = 0; i < blockSize; ++i) {
        positive[i] = 0.5f;
        negative[i] = -0.5f;
    }
    write_block(writer, 0, positive, 100);
    expect(0, 100, silence);
    nl_loopback_select(loop, writer);
    write_block(35, 0, positive, 100);
    expect(0, 100, silence);
    write_block(writer, 0, positive, 100);
    write_block(writer, 128, negative, 100);
    Block counted;
    assert(nl_loopback_read(loop, 0, counted, blockSize, 100, 250) == blockSize);
    assert(!memcmp(counted, positive, sizeof counted));
    assert(nl_loopback_read(loop, 0, counted, blockSize, 351, 250) == 0);
    assert(!memcmp(counted, silence, sizeof counted));
    expect(0, 100, positive);
    expect(0, 100, positive);
    expect(128, 100, negative);
    expect(256, 100, silence);
    expect(0, 351, silence);
    expect(0, 99, silence);
    Block mixed, startup;
    receive(64, 100, mixed);
    for (size_t i = 0; i < blockSize; ++i) assert(mixed[i] == (i < 64 ? positive[0] : negative[0]));
    receive(-64, 100, startup);
    for (size_t i = 0; i < blockSize; ++i) assert(startup[i] == (i < 64 ? 0 : positive[0]));

    expect(capacity, 100, silence);
    expect(INT64_C(1) << 32, 100, silence);
    write_block(writer, capacity, negative, 100);
    expect(0, 100, silence);
    expect(capacity, 100, negative);
    nl_loopback_select(loop, 0);
    expect(capacity, 100, silence);
    nl_loopback_select(loop, writer);
    expect(capacity, 100, silence);
    const float invalid[] = {NAN, -INFINITY, INFINITY, 9.0f, -2.0f};
    nl_loopback_write(loop, writer, 1024, invalid, 5, 100);
    expect(1024, 100, silence);
    float guard = 0.25f;
    nl_loopback_read(loop, 0, &guard, UINT32_MAX, 100, 250);
    assert(guard == 0.25f);

    // Thirty minutes of synthetic samples, accelerated.
    const int64_t total = INT64_C(1800) * 48000;
    for (int64_t i = 0; i < total; i += blockSize) {
        const int64_t frame = i + (INT64_C(1) << 32);
        const uint64_t now = (uint64_t)(i / 48) + 1;
        write_block(writer, frame, (i / blockSize) % 2 ? negative : positive, now);
        if (i >= 384) expect(frame - 384, now, (i / blockSize) % 2 ? positive : negative);
    }

    pthread_t thread;
    assert(!pthread_create(&thread, NULL, producer, NULL));
    while (!atomic_load(&started)) sched_yield();
    for (int i = 0; i < 40000; ++i) {
        Block block;
        receive(0, 100, block);
        for (size_t j = 0; j < blockSize; ++j) assert(block[j] == 0 || block[j] == positive[0]);
        receive(capacity, 100, block);
        for (size_t j = 0; j < blockSize; ++j) assert(block[j] == 0 || block[j] == negative[0]);
    }
    assert(!pthread_join(thread, NULL));
    nl_loopback_destroy(loop);
    puts("PASS driver loopback: writer filter, timing, duplicate readers, expiry, restart, invalid PCM, 86,400,000 frames, concurrent wraps");
    return 0;
}
