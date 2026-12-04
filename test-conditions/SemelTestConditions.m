//
//  SemelTestConditions.m
//  SemelTestConditions
//
//  Sets the conditions a test run must not depend on, in the process it is inserted into:
//  starts the wall clock at SEMEL_CLOCK_START (seconds since 1970) and lets it run from
//  there, moves it by SEMEL_CLOCK_SHIFT seconds, and sets Foundation's locale to
//  SEMEL_LOCALE (B-172). Semel ships it beside its executables: TestBundleRunner inserts it
//  to fix the clock's start, the locale and the random seed of every run, and
//  scripts/verify-tests.sh to move the clock, the zone and the locale and compare.
//
//  The clock starts at a fixed moment rather than standing still there (the owner,
//  2026-12-03): a frozen clock never reaches a deadline a test waits for. So two runs read
//  times a few milliseconds apart, and a test whose result shows them differs; that is
//  left to the verifier.
//
//  A file's times are the kernel's, set from the real clock, so they are moved by the same
//  distance where they cross into the process: added where they are read (the stat family,
//  getattrlist, getattrlistbulk), taken off where a program sets them (utimes and the like,
//  setattrlist). A file written during a run then reads as written at the run's time, and
//  `prune(olderThan: Date() - 60)` keeps it (the owner, 2026-12-03).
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
//  the wall clock is set: CLOCK_MONOTONIC, CLOCK_UPTIME_RAW and mach_absolute_time keep
//  real time, so timeouts and expectations still expire when they should.
//
//  With SEMEL_RANDOM_SEED, every source of random bytes another image can call is replaced
//  by one generator seeded from it: getentropy, the arc4random family, uuid_generate and
//  uuid_generate_random, SecRandomCopyBytes and CCRandomGenerateBytes. So UUID(), Swift's
//  SystemRandomNumberGenerator and `.random(in:)` give the same values in every run with
//  one seed (2026-12-03-semel-test-leaves-design.md). A call inside one image does not go
//  through dyld's interposing: a generator reached only that way keeps its own
//  randomness, and SemelCLITests' TestConditionsRandomTests says which routes are held.
//  Without the variable, each call goes to the system's own. In an XCTest run the generator
//  starts again at each test, from the seed and the test's name, so what a test draws does
//  not depend on which tests ran before it, nor on whether they failed: XCTest itself draws
//  when it records a failure.
//
//  ISSUE: XCTest's own "started at" line does not move; it reads the time by a route
//  these four calls do not cover. Code under test that took the same route would read the
//  real time unseen. SemelCLITests' TestConditionsClockTests checks Date(), Date.now,
//  CFAbsoluteTimeGetCurrent, time and gettimeofday start where the run says.
//

#import <CommonCrypto/CommonRandom.h>
#import <Foundation/Foundation.h>
#import <Security/SecRandom.h>
#include <fcntl.h>
#include <sys/attr.h>
#include <sys/stat.h>
#include <errno.h>
#include <os/lock.h>
#include <sys/random.h>
#include <objc/message.h>
#include <objc/runtime.h>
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

enum { nanosecondsPerSecond = 1000000000, microsecondsPerSecond = 1000000, nanosecondsPerMicrosecond = 1000 };

/// What is added to the real wall clock, in nanoseconds: with SEMEL_CLOCK_START, the
/// distance from the real time of the first read to that start, so the clock reads the
/// start then and runs on from it; then SEMEL_CLOCK_SHIFT. Taken once per process, under
/// an unfair lock rather than dispatch_once: the C library stats files while the process
/// starts, before libdispatch can run anything.
static os_unfair_lock clockLock = OS_UNFAIR_LOCK_INIT;

static int64_t clockOffset(void) {
    static int taken;
    static int64_t offset;
    os_unfair_lock_lock(&clockLock);
    if (!taken) {
        const char *start = getenv("SEMEL_CLOCK_START");
        int64_t realNow = (int64_t)clock_gettime_nsec_np(CLOCK_REALTIME);
        int64_t fromStart = (start != NULL && *start != '\0')
            ? strtoll(start, NULL, 10) * nanosecondsPerSecond - realNow : 0;
        offset = fromStart + shiftSeconds() * nanosecondsPerSecond;
        taken = 1;
    }
    int64_t answer = offset;
    os_unfair_lock_unlock(&clockLock);
    return answer;
}

/// The wall clock as the run sees it, in nanoseconds since 1970.
static int64_t wallClock(void) {
    return (int64_t)clock_gettime_nsec_np(CLOCK_REALTIME) + clockOffset();
}

/// Sets the locale, unless SEMEL_LOCALE is absent or `-`, which leaves the user's own; then
/// says the library is in the process, so the verifier never takes an unshifted run for a
/// shifted one: macOS drops DYLD_INSERT_LIBRARIES without a word for a protected program,
/// `sandbox-exec` among them, and for a program signed with the hardened runtime.
static void reseedForTest(const char *name);

/// Told by XCTest when each test starts. Made a test observer at run time, when XCTest is in
/// the process: the library does not link it, and a program that is not a test run has none.
@interface SemelTestSeedObserver : NSObject
@end

@implementation SemelTestSeedObserver
- (void)testCaseWillStart:(id)testCase {
    reseedForTest([[testCase name] UTF8String]);
}
@end

/// Adds the observer once XCTest has loaded the test bundle, before its first test: the
/// observation center then exists, and is XCTest's to make, not this library's.
static void observeTests(void) {
    if (getenv("SEMEL_RANDOM_SEED") == NULL) {
        return;
    }
    static id token;
    token = [[NSNotificationCenter defaultCenter] addObserverForName:NSBundleDidLoadNotification object:nil queue:nil
                                                          usingBlock:^(NSNotification *notification) {
        Class center = NSClassFromString(@"XCTestObservationCenter");
        Protocol *observation = objc_getProtocol("XCTestObservation");
        if (center == Nil || observation == NULL || token == nil) {
            return;
        }
        [[NSNotificationCenter defaultCenter] removeObserver:token];
        token = nil;
        class_addProtocol([SemelTestSeedObserver class], observation);
        static SemelTestSeedObserver *observer;
        observer = [SemelTestSeedObserver new];
        id (*sendGetter)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
        void (*sendAdd)(id, SEL, id) = (void (*)(id, SEL, id))objc_msgSend;
        id shared = sendGetter(center, NSSelectorFromString(@"sharedTestObservationCenter"));
        sendAdd(shared, NSSelectorFromString(@"addTestObserver:"), observer);
    }];
}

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
    const char *start = getenv("SEMEL_CLOCK_START");
    clockOffset();
    observeTests();
    fprintf(stderr, "semel-test-conditions: active, clock moved %lld seconds, clock start %s, locale %s, random seed %s\n",
            shiftSeconds(), start ? start : "-", locale ? locale : "-", seed ? seed : "-");
}

static int shifted_clock_gettime(clockid_t clockID, struct timespec *time) {
    if (clockID != CLOCK_REALTIME) {
        return clock_gettime(clockID, time);
    }
    if (time == NULL) {
        errno = EFAULT;
        return -1;
    }
    int64_t now = wallClock();
    time->tv_sec = (time_t)(now / nanosecondsPerSecond);
    time->tv_nsec = (long)(now % nanosecondsPerSecond);
    return 0;
}

static uint64_t shifted_clock_gettime_nsec_np(clockid_t clockID) {
    if (clockID != CLOCK_REALTIME) {
        return clock_gettime_nsec_np(clockID);
    }
    return (uint64_t)wallClock();
}

static int shifted_gettimeofday(struct timeval *time, void *zone) {
    int result = gettimeofday(time, zone);
    if (result == 0 && time != NULL) {
        int64_t microseconds = wallClock() / nanosecondsPerMicrosecond;
        time->tv_sec = (time_t)(microseconds / microsecondsPerSecond);
        time->tv_usec = (suseconds_t)(microseconds % microsecondsPerSecond);
    }
    return result;
}

static time_t shifted_time(time_t *output) {
    time_t now = (time_t)(wallClock() / nanosecondsPerSecond);
    if (output != NULL) {
        *output = now;
    }
    return now;
}

// MARK: - File times

static void moveTimespec(struct timespec *time, int64_t offset) {
    int64_t nanoseconds = (int64_t)time->tv_sec * nanosecondsPerSecond + time->tv_nsec + offset;
    int64_t seconds = nanoseconds / nanosecondsPerSecond;
    int64_t remainder = nanoseconds % nanosecondsPerSecond;
    if (remainder < 0) {
        remainder += nanosecondsPerSecond;
        seconds -= 1;
    }
    time->tv_sec = (time_t)seconds;
    time->tv_nsec = (long)remainder;
}

static void moveTimeval(struct timeval *time, int64_t offset) {
    struct timespec spec = { time->tv_sec, (long)time->tv_usec * nanosecondsPerMicrosecond };
    moveTimespec(&spec, offset);
    time->tv_sec = spec.tv_sec;
    time->tv_usec = (suseconds_t)(spec.tv_nsec / nanosecondsPerMicrosecond);
}

static void moveStat(struct stat *status) {
    int64_t offset = clockOffset();
    if (offset == 0 || status == NULL) {
        return;
    }
    moveTimespec(&status->st_atimespec, offset);
    moveTimespec(&status->st_mtimespec, offset);
    moveTimespec(&status->st_ctimespec, offset);
    moveTimespec(&status->st_birthtimespec, offset);
}

static int moved_stat(const char *path, struct stat *status) {
    int result = stat(path, status);
    if (result == 0) {
        moveStat(status);
    }
    return result;
}

static int moved_lstat(const char *path, struct stat *status) {
    int result = lstat(path, status);
    if (result == 0) {
        moveStat(status);
    }
    return result;
}

static int moved_fstat(int descriptor, struct stat *status) {
    int result = fstat(descriptor, status);
    if (result == 0) {
        moveStat(status);
    }
    return result;
}

static int moved_fstatat(int folder, const char *path, struct stat *status, int flags) {
    int result = fstatat(folder, path, status, flags);
    if (result == 0) {
        moveStat(status);
    }
    return result;
}

/// The size of each common attribute in a packed attribute buffer, in bit order from
/// ATTR_CMN_NAME (getattrlist(2)): 0 for one with no fixed size of its own here.
static const uint32_t commonAttributeSizes[32] = {
    8, 4, 8, 4, 4, 8, 8, 8, 4,           // name, devid, fsid, objtype, objtag, objid, objpermanentid, parobjid, script
    16, 16, 16, 16, 16,                  // crtime, modtime, chgtime, acctime, bkuptime
    32, 4, 4, 4, 4, 4, 4, 4,             // fndrinfo, ownerid, grpid, accessmask, flags, gen_count, document_id, useraccess
    8, 16, 16, 8, 8, 8,                  // extended_security, uuid, grpuuid, fileid, parentid, fullpath
    16, 4, 4, 0,                         // addedtime, error, data_protect_flags, returned_attrs (read first)
};

static int isCommonTime(uint32_t bit) {
    return bit == ATTR_CMN_CRTIME || bit == ATTR_CMN_MODTIME || bit == ATTR_CMN_CHGTIME
        || bit == ATTR_CMN_ACCTIME || bit == ATTR_CMN_BKUPTIME || bit == ATTR_CMN_ADDEDTIME;
}

/// Moves the common times in one packed entry: `attributes` points just past its length
/// word, and `limit` is its end. With ATTR_CMN_RETURNED_ATTRS asked for, the attributes
/// packed are those returned, unless FSOPT_PACK_INVAL_ATTRS packs every one asked for.
static void moveAttributeTimes(const struct attrlist *asked, uint8_t *attributes, uint8_t *limit,
                               uint64_t options, int64_t offset) {
    attrgroup_t present = asked->commonattr;
    uint8_t *cursor = attributes;
    if (asked->commonattr & ATTR_CMN_RETURNED_ATTRS) {
        if (cursor + sizeof(attribute_set_t) > limit) {
            return;
        }
        attribute_set_t returned;
        memcpy(&returned, cursor, sizeof(returned));
        cursor += sizeof(attribute_set_t);
        if (!(options & FSOPT_PACK_INVAL_ATTRS)) {
            present = returned.commonattr & asked->commonattr;
        }
    }
    for (uint32_t index = 0; index < 31; index++) {
        uint32_t bit = 1u << index;
        if (!(present & bit)) {
            continue;
        }
        uint32_t size = commonAttributeSizes[index];
        if (cursor + size > limit) {
            return;
        }
        if (isCommonTime(bit)) {
            struct timespec time;
            memcpy(&time, cursor, sizeof(time));
            moveTimespec(&time, offset);
            memcpy(cursor, &time, sizeof(time));
        }
        cursor += size;
    }
}

static void moveAttributeBuffer(const struct attrlist *asked, void *buffer, size_t size, uint64_t options, int64_t sign) {
    int64_t offset = clockOffset() * sign;
    if (offset == 0 || asked == NULL || buffer == NULL || size < sizeof(uint32_t)) {
        return;
    }
    uint32_t length;
    memcpy(&length, buffer, sizeof(length));
    uint8_t *limit = (uint8_t *)buffer + (length < size ? length : size);
    moveAttributeTimes(asked, (uint8_t *)buffer + sizeof(uint32_t), limit, options, offset);
}

/// A set call's buffer has no length word: its attributes start at once, in the order asked.
static void moveSettableTimes(const struct attrlist *asked, void *buffer, size_t size) {
    int64_t offset = clockOffset();
    if (offset == 0 || asked == NULL || buffer == NULL) {
        return;
    }
    struct attrlist withoutReturned = *asked;
    withoutReturned.commonattr &= ~ATTR_CMN_RETURNED_ATTRS;
    moveAttributeTimes(&withoutReturned, buffer, (uint8_t *)buffer + size, 0, -offset);
}

static int moved_getattrlist(const char *path, struct attrlist *asked, void *buffer, size_t size, unsigned int options) {
    int result = getattrlist(path, asked, buffer, size, options);
    if (result == 0) {
        moveAttributeBuffer(asked, buffer, size, options, 1);
    }
    return result;
}

static int moved_fgetattrlist(int descriptor, struct attrlist *asked, void *buffer, size_t size, unsigned int options) {
    int result = fgetattrlist(descriptor, asked, buffer, size, options);
    if (result == 0) {
        moveAttributeBuffer(asked, buffer, size, options, 1);
    }
    return result;
}

static int moved_getattrlistat(int folder, const char *path, struct attrlist *asked, void *buffer, size_t size,
                               unsigned long options) {
    int result = getattrlistat(folder, path, asked, buffer, size, options);
    if (result == 0) {
        moveAttributeBuffer(asked, buffer, size, options, 1);
    }
    return result;
}

/// Each entry of a bulk read is a length and that entry's attributes, its returned set first.
static int moved_getattrlistbulk(int folder, struct attrlist *asked, void *buffer, size_t size, uint64_t options) {
    int count = getattrlistbulk(folder, asked, buffer, size, options);
    int64_t offset = clockOffset();
    if (count <= 0 || offset == 0) {
        return count;
    }
    uint8_t *entry = buffer;
    uint8_t *end = (uint8_t *)buffer + size;
    for (int index = 0; index < count && entry + sizeof(uint32_t) <= end; index++) {
        uint32_t length;
        memcpy(&length, entry, sizeof(length));
        if (length < sizeof(uint32_t) || entry + length > end) {
            break;
        }
        moveAttributeTimes(asked, entry + sizeof(uint32_t), entry + length, options, offset);
        entry += length;
    }
    return count;
}

/// A program sets a time it read, or one from the run's clock: the distance comes off, so
/// the kernel keeps real times and every read moves them alike.
static int moved_setattrlist(const char *path, struct attrlist *asked, void *buffer, size_t size, unsigned int options) {
    moveSettableTimes(asked, buffer, size);
    return setattrlist(path, asked, buffer, size, options);
}

static int moved_fsetattrlist(int descriptor, struct attrlist *asked, void *buffer, size_t size, unsigned int options) {
    moveSettableTimes(asked, buffer, size);
    return fsetattrlist(descriptor, asked, buffer, size, options);
}

static int moved_setattrlistat(int folder, const char *path, struct attrlist *asked, void *buffer, size_t size,
                               uint32_t options) {
    moveSettableTimes(asked, buffer, size);
    return setattrlistat(folder, path, asked, buffer, size, options);
}

/// The times a set call carries, as at most `count` timevals, from the run's clock to the
/// real one; a NULL list means now, which the kernel takes from the real clock itself.
static const struct timeval *realTimevals(const struct timeval *given, struct timeval *real, int count) {
    int64_t offset = clockOffset();
    if (given == NULL || offset == 0) {
        return given;
    }
    for (int index = 0; index < count; index++) {
        real[index] = given[index];
        moveTimeval(&real[index], -offset);
    }
    return real;
}

/// As realTimevals, leaving UTIME_NOW and UTIME_OMIT as they are.
static const struct timespec *realTimespecs(const struct timespec *given, struct timespec *real) {
    int64_t offset = clockOffset();
    if (given == NULL || offset == 0) {
        return given;
    }
    for (int index = 0; index < 2; index++) {
        real[index] = given[index];
        if (real[index].tv_nsec != UTIME_NOW && real[index].tv_nsec != UTIME_OMIT) {
            moveTimespec(&real[index], -offset);
        }
    }
    return real;
}

static int moved_utimes(const char *path, const struct timeval times[2]) {
    struct timeval real[2];
    return utimes(path, realTimevals(times, real, 2));
}

static int moved_lutimes(const char *path, const struct timeval times[2]) {
    struct timeval real[2];
    return lutimes(path, realTimevals(times, real, 2));
}

static int moved_futimes(int descriptor, const struct timeval times[2]) {
    struct timeval real[2];
    return futimes(descriptor, realTimevals(times, real, 2));
}

static int moved_utimensat(int folder, const char *path, const struct timespec times[2], int flags) {
    struct timespec real[2];
    return utimensat(folder, path, realTimespecs(times, real), flags);
}

static int moved_futimens(int descriptor, const struct timespec times[2]) {
    struct timespec real[2];
    return futimens(descriptor, realTimespecs(times, real));
}

// MARK: - Random bytes

/// SplitMix64 over one process-wide state, seeded from SEMEL_RANDOM_SEED on first use.
/// Not for secrets: its only property that matters is that one seed gives one sequence.
static os_unfair_lock randomLock = OS_UNFAIR_LOCK_INIT;
static uint64_t randomState;
static uint64_t randomSeed;
static int randomSeedRead;
static int randomSeeded;

static int seeded(void) {
    os_unfair_lock_lock(&randomLock);
    if (!randomSeedRead) {
        const char *text = getenv("SEMEL_RANDOM_SEED");
        randomSeeded = text != NULL && *text != '\0';
        randomSeed = randomSeeded ? strtoull(text, NULL, 10) : 0;
        randomState = randomSeed;
        randomSeedRead = 1;
    }
    int answer = randomSeeded;
    os_unfair_lock_unlock(&randomLock);
    return answer;
}

/// Starts the generator again for the test named `name`: the seed mixed with the name's
/// FNV-1a hash, so each test has a sequence of its own.
static void reseedForTest(const char *name) {
    if (!seeded() || name == NULL) {
        return;
    }
    uint64_t hash = 0xCBF29CE484222325ULL;
    for (const char *character = name; *character != '\0'; character++) {
        hash = (hash ^ (uint8_t)*character) * 0x100000001B3ULL;
    }
    os_unfair_lock_lock(&randomLock);
    randomState = randomSeed ^ hash;
    os_unfair_lock_unlock(&randomLock);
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
INTERPOSE(moved_stat, stat)
INTERPOSE(moved_lstat, lstat)
INTERPOSE(moved_fstat, fstat)
INTERPOSE(moved_fstatat, fstatat)
INTERPOSE(moved_getattrlist, getattrlist)
INTERPOSE(moved_fgetattrlist, fgetattrlist)
INTERPOSE(moved_getattrlistat, getattrlistat)
INTERPOSE(moved_getattrlistbulk, getattrlistbulk)
INTERPOSE(moved_setattrlist, setattrlist)
INTERPOSE(moved_fsetattrlist, fsetattrlist)
INTERPOSE(moved_setattrlistat, setattrlistat)
INTERPOSE(moved_utimes, utimes)
INTERPOSE(moved_lutimes, lutimes)
INTERPOSE(moved_futimes, futimes)
INTERPOSE(moved_utimensat, utimensat)
INTERPOSE(moved_futimens, futimens)
