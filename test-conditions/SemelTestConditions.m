//
//  SemelTestConditions.m
//  SemelTestConditions
//
//  Sets the conditions a test run must not depend on, in the process it is inserted into:
//  moves the wall clock by SEMEL_CLOCK_SHIFT seconds, and sets Foundation's locale to
//  SEMEL_LOCALE, so a test whose result depends on either shows it (B-172). Semel ships it
//  beside its executables: TestBundleRunner inserts it to fix the locale of every run, and
//  scripts/verify-tests.sh to move the clock, the zone and the locale and compare.
//
//  The locale is here because nothing outside the process sets it: Locale.current is read
//  from the user's preferences (AppleLocale, with its region), not from LANG or LC_ALL,
//  `xctest` refuses the `-AppleLocale` argument that would set it, and a preferences home
//  of its own (CFFIXED_USER_HOME) does not move it. Set in the argument domain, in memory,
//  before any test runs, it takes, with the language alone as the preferred languages.
//
//  Inserted with DYLD_INSERT_LIBRARIES; each replacement is installed by dyld through the
//  __interpose section, and so reaches every reader in the process: the test, the code
//  under test, its dependencies and Foundation's Date and CFAbsoluteTimeGetCurrent. Only
//  the wall clock moves: CLOCK_MONOTONIC, CLOCK_UPTIME_RAW and mach_absolute_time keep
//  real time, so timeouts and expectations still expire when they should.
//
//  With SEMEL_RANDOM_SEED, every source of random bytes another image can call is replaced
//  by one generator seeded from it: getentropy, the arc4random family, uuid_generate and
//  uuid_generate_random, SecRandomCopyBytes and CCRandomGenerateBytes. So UUID(), Swift's
//  SystemRandomNumberGenerator and `.random(in:)` give the same values in every run with
//  one seed (2026-12-03-semel-test-leaves-design.md). A call inside one image does not go
//  through dyld's interposing: a generator reached only that way keeps its own
//  randomness, and SemelCLITests' TestConditionsRandomTests says which routes are held.
//  Without the variable, each call goes to the system's own.
//
//  ISSUE: XCTest's own "started at" line does not move; it reads the time by a route
//  these four calls do not cover. Code under test that took the same route would read the
//  real time unseen. Date(), Date.now and CFAbsoluteTimeGetCurrent are checked to move.
//

#import <CommonCrypto/CommonRandom.h>
#import <Foundation/Foundation.h>
#import <Security/SecRandom.h>
#include <errno.h>
#include <os/lock.h>
#include <sys/random.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>
#include <uuid/uuid.h>

static long long shiftSeconds(void) {
    const char *text = getenv("SEMEL_CLOCK_SHIFT");
    return text ? atoll(text) : 0;
}

/// Sets the locale, unless SEMEL_LOCALE is absent or `-`, which leaves the user's own; then
/// says the library is in the process, so the verifier never takes an unshifted run for a
/// shifted one: macOS drops DYLD_INSERT_LIBRARIES without a word for a protected program,
/// `sandbox-exec` among them, and for a program signed with the hardened runtime.
__attribute__((constructor)) static void setConditions(void) {
    const char *locale = getenv("SEMEL_LOCALE");
    if (locale != NULL && strcmp(locale, "-") != 0) {
        NSString *identifier = [NSString stringWithUTF8String:locale];
        NSString *language = [[identifier componentsSeparatedByString:@"_"] firstObject];
        // Added to the argument domain, never put in its place: it holds the process's own
        // arguments, and xctest reads its -XCTest selection from there.
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        NSMutableDictionary *arguments = [[defaults volatileDomainForName:NSArgumentDomain] mutableCopy] ?: [NSMutableDictionary dictionary];
        arguments[@"AppleLocale"] = identifier;
        arguments[@"AppleLanguages"] = @[ language ];
        [defaults setVolatileDomain:arguments forName:NSArgumentDomain];
    }
    const char *seed = getenv("SEMEL_RANDOM_SEED");
    fprintf(stderr, "semel-test-conditions: active, clock moved %lld seconds, locale %s, random seed %s\n",
            shiftSeconds(), locale ? locale : "-", seed ? seed : "-");
}

static int shifted_clock_gettime(clockid_t clockID, struct timespec *time) {
    int result = clock_gettime(clockID, time);
    if (result == 0 && clockID == CLOCK_REALTIME) {
        time->tv_sec += shiftSeconds();
    }
    return result;
}

static uint64_t shifted_clock_gettime_nsec_np(clockid_t clockID) {
    uint64_t nanoseconds = clock_gettime_nsec_np(clockID);
    if (clockID == CLOCK_REALTIME && nanoseconds != 0) {
        nanoseconds += (uint64_t)(shiftSeconds() * 1000000000LL);
    }
    return nanoseconds;
}

static int shifted_gettimeofday(struct timeval *time, void *zone) {
    int result = gettimeofday(time, zone);
    if (result == 0 && time != NULL) {
        time->tv_sec += shiftSeconds();
    }
    return result;
}

static time_t shifted_time(time_t *output) {
    time_t now = time(NULL) + (time_t)shiftSeconds();
    if (output != NULL) {
        *output = now;
    }
    return now;
}

// MARK: - Random bytes

/// SplitMix64 over one process-wide state, seeded from SEMEL_RANDOM_SEED on first use.
/// Not for secrets: its only property that matters is that one seed gives one sequence.
static os_unfair_lock randomLock = OS_UNFAIR_LOCK_INIT;
static uint64_t randomState;
static int randomSeedRead;
static int randomSeeded;

static int seeded(void) {
    os_unfair_lock_lock(&randomLock);
    if (!randomSeedRead) {
        const char *text = getenv("SEMEL_RANDOM_SEED");
        randomSeeded = text != NULL && *text != '\0';
        randomState = randomSeeded ? strtoull(text, NULL, 10) : 0;
        randomSeedRead = 1;
    }
    int answer = randomSeeded;
    os_unfair_lock_unlock(&randomLock);
    return answer;
}

static uint64_t nextRandom(void) {
    os_unfair_lock_lock(&randomLock);
    randomState += 0x9E3779B97F4A7C15ULL;
    uint64_t mixed = randomState;
    os_unfair_lock_unlock(&randomLock);
    mixed = (mixed ^ (mixed >> 30)) * 0xBF58476D1CE4E5B9ULL;
    mixed = (mixed ^ (mixed >> 27)) * 0x94D049BB133111EBULL;
    return mixed ^ (mixed >> 31);
}

static void fillRandom(void *buffer, size_t length) {
    uint8_t *bytes = buffer;
    for (size_t offset = 0; offset < length; offset += sizeof(uint64_t)) {
        uint64_t value = nextRandom();
        size_t count = length - offset < sizeof(uint64_t) ? length - offset : sizeof(uint64_t);
        memcpy(bytes + offset, &value, count);
    }
}

/// getentropy's limit and error, kept: a caller that relies on them sees no difference.
enum { entropyLimit = 256 };

static int seeded_getentropy(void *buffer, size_t length) {
    if (!seeded()) {
        return getentropy(buffer, length);
    }
    if (length > entropyLimit) {
        errno = EINVAL;
        return -1;
    }
    fillRandom(buffer, length);
    return 0;
}

static uint32_t seeded_arc4random(void) {
    if (!seeded()) {
        return arc4random();
    }
    return (uint32_t)nextRandom();
}

static void seeded_arc4random_buf(void *buffer, size_t length) {
    if (!seeded()) {
        arc4random_buf(buffer, length);
        return;
    }
    fillRandom(buffer, length);
}

/// Uniform below `bound`: values in the last, short span of 2^32 are drawn again, as
/// arc4random_uniform does, so no value is likelier than another.
static uint32_t seeded_arc4random_uniform(uint32_t bound) {
    if (!seeded()) {
        return arc4random_uniform(bound);
    }
    if (bound < 2) {
        return 0;
    }
    uint32_t smallest = (uint32_t)(-bound) % bound;
    for (;;) {
        uint32_t value = (uint32_t)nextRandom();
        if (value >= smallest) {
            return value % bound;
        }
    }
}

/// A version 4 UUID from the generator: its version and variant bits as the system's.
enum { uuidVersionByte = 6, uuidVariantByte = 8 };

static void seededUUID(uuid_t output) {
    fillRandom(output, sizeof(uuid_t));
    output[uuidVersionByte] = (output[uuidVersionByte] & 0x0F) | 0x40;
    output[uuidVariantByte] = (output[uuidVariantByte] & 0x3F) | 0x80;
}

static void seeded_uuid_generate_random(uuid_t output) {
    if (!seeded()) {
        uuid_generate_random(output);
        return;
    }
    seededUUID(output);
}

static void seeded_uuid_generate(uuid_t output) {
    if (!seeded()) {
        uuid_generate(output);
        return;
    }
    seededUUID(output);
}

static int seeded_SecRandomCopyBytes(SecRandomRef generator, size_t count, void *bytes) {
    if (!seeded()) {
        return SecRandomCopyBytes(generator, count, bytes);
    }
    fillRandom(bytes, count);
    return errSecSuccess;
}

static CCRNGStatus seeded_CCRandomGenerateBytes(void *bytes, size_t count) {
    if (!seeded()) {
        return CCRandomGenerateBytes(bytes, count);
    }
    fillRandom(bytes, count);
    return kCCSuccess;
}

/// corecrypto's generator, which CryptoKit draws its keys and nonces from: `ccrng` hands
/// back a state whose first field is the function that fills a buffer. Not in a public
/// header, hence the declaration; its shape is corecrypto's published source's.
struct ccrng_state {
    int (*generate)(struct ccrng_state *state, size_t length, void *output);
};
struct ccrng_state *ccrng(int *error);

static int seededGenerate(struct ccrng_state *state, size_t length, void *output) {
    fillRandom(output, length);
    return 0;
}

static struct ccrng_state seededGenerator = { seededGenerate };

static struct ccrng_state *seeded_ccrng(int *error) {
    if (!seeded()) {
        return ccrng(error);
    }
    if (error != NULL) {
        *error = 0;
    }
    return &seededGenerator;
}

#define INTERPOSE(replacement, original)                                                   \
    __attribute__((used)) static struct { const void *replacing; const void *replaced; }  \
    interpose_##original __attribute__((section("__DATA,__interpose"))) =                 \
        { (const void *)replacement, (const void *)original };

INTERPOSE(shifted_clock_gettime, clock_gettime)
INTERPOSE(shifted_clock_gettime_nsec_np, clock_gettime_nsec_np)
INTERPOSE(shifted_gettimeofday, gettimeofday)
INTERPOSE(shifted_time, time)
INTERPOSE(seeded_getentropy, getentropy)
INTERPOSE(seeded_arc4random, arc4random)
INTERPOSE(seeded_arc4random_buf, arc4random_buf)
INTERPOSE(seeded_arc4random_uniform, arc4random_uniform)
INTERPOSE(seeded_uuid_generate_random, uuid_generate_random)
INTERPOSE(seeded_uuid_generate, uuid_generate)
INTERPOSE(seeded_SecRandomCopyBytes, SecRandomCopyBytes)
INTERPOSE(seeded_CCRandomGenerateBytes, CCRandomGenerateBytes)
INTERPOSE(seeded_ccrng, ccrng)
