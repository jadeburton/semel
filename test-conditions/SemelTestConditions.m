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
//  ISSUE: XCTest's own "started at" line does not move; it reads the time by a route
//  these four calls do not cover. Code under test that took the same route would read the
//  real time unseen. Date(), Date.now and CFAbsoluteTimeGetCurrent are checked to move.
//

#import <Foundation/Foundation.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include <time.h>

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
    fprintf(stderr, "semel-test-conditions: active, clock moved %lld seconds, locale %s\n",
            shiftSeconds(), locale ? locale : "-");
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

#define INTERPOSE(replacement, original)                                                   \
    __attribute__((used)) static struct { const void *replacing; const void *replaced; }  \
    interpose_##original __attribute__((section("__DATA,__interpose"))) =                 \
        { (const void *)replacement, (const void *)original };

INTERPOSE(shifted_clock_gettime, clock_gettime)
INTERPOSE(shifted_clock_gettime_nsec_np, clock_gettime_nsec_np)
INTERPOSE(shifted_gettimeofday, gettimeofday)
INTERPOSE(shifted_time, time)
