//
//  ShippedTestCalls.swift
//  SemelSwift
//
//  The test call list Semel ships (B-172, the test-leaves design, step 4): what a test may
//  call, for every project, under the project's own list.
//
//  A test runs with every way to vary held at the leaves, the calls into the OS: the clock
//  starts at a declared time, randomness comes from a declared seed, the time zone, locale
//  and hashing are fixed, files and the network are confined, and the system's services
//  are denied but a few. So a call into the SDK is pure unless this list says otherwise,
//  and what it says is where a leaf cannot be held: elapsed time, addresses, the host and
//  the process, other programs. And it names the clock's readers, which the verifier runs
//  again under a shifted clock. A project's list adds the code the walk cannot read and the
//  SDK does not hold: another package's modules, a binary framework.
//
//  Its text is part of the walk's version: a change moves `TestCallWalker`'s
//  `implementationVersion`, which `TestCallListTests` checks against the text's digest, so
//  every class is decided again.
//

extension TestCallList {

    static let shipped = #"""
        # The list Semel ships. One line each: <class> <pattern>  # why
        # class: pure | sandboxed | clock | ambient. pattern: Module.Name, Module.Prefix*, usr:<USR> or usr:<prefix>*.
        # Most specific wins: an exact USR, an exact name, the longest USR prefix, the longest name prefix.
        # A call into the SDK no line names is pure, as is a C or Objective-C declaration with no module;
        # a call into other code no line names is ambient.

        # ── The wall clock: held at a declared start, and shifted by the verifier ──
        clock Foundation.Date.init()  # now
        clock Foundation.Date.now*  # now
        clock Foundation.Date.init(timeIntervalSinceNow:)  # now, moved
        clock Foundation.Date.timeIntervalSinceNow*  # measured from now
        clock usr:c:@F@CFAbsoluteTimeGetCurrent  # now
        clock usr:c:@F@time  # now
        clock usr:c:@F@gettimeofday  # now
        clock usr:c:@F@SecTrust*  # trustd checks certificates against the real clock, not the run's

        # ── Elapsed time: kept real, so timeouts expire; differences are the verifier's to find ──
        clock _Concurrency.ContinuousClock.now*  # elapsed time
        clock _Concurrency.ContinuousClock.Instant.now*  # elapsed time
        clock _Concurrency.SuspendingClock.now*  # elapsed time
        clock _Concurrency.SuspendingClock.Instant.now*  # elapsed time
        clock Dispatch.DispatchTime.now()  # elapsed time
        clock usr:c:objc(cs)NSProcessInfo(im)systemUptime  # elapsed time
        clock usr:c:objc(cs)NSProcessInfo(py)systemUptime  # elapsed time
        clock usr:c:@F@clock_gettime  # elapsed time, by the monotonic clocks
        clock usr:c:@F@clock_gettime_nsec_np  # the same
        clock usr:c:@F@mach_absolute_time  # elapsed time
        clock usr:c:@F@mach_continuous_time  # elapsed time
        clock usr:c:@F@mach_approximate_time  # elapsed time
        clock usr:c:@F@CACurrentMediaTime  # elapsed time

        # ── Addresses: randomised at every launch ──
        ambient Swift.ObjectIdentifier.hash(into:)  # an address
        ambient Swift.ObjectIdentifier.hashValue*  # an address
        ambient Swift.Unmanaged.toOpaque()  # an address

        # ── The host and the process: neither declared nor held. Objective-C members by USR, as the index names them ──
        ambient usr:c:objc(cs)NSProcessInfo*  # the host, the process, the hardware
        pure usr:c:objc(cs)NSProcessInfo(cm)processInfo  # the process's own record
        pure usr:c:objc(cs)NSProcessInfo(cpy)processInfo  # the same
        pure usr:c:objc(cs)NSProcessInfo(im)environment  # declared: the runner passes its own alone
        pure usr:c:objc(cs)NSProcessInfo(py)environment  # the same
        pure usr:c:objc(cs)NSProcessInfo(im)arguments  # declared: the runner's
        pure usr:c:objc(cs)NSProcessInfo(py)arguments  # the same
        ambient usr:c:objc(cs)NSHost*  # the host
        ambient usr:c:@F@gethostname  # the host
        ambient usr:c:@F@uname  # the host
        ambient usr:c:@F@sysctl*  # the host and its hardware
        ambient usr:c:@F@getpid  # the process
        ambient usr:c:@F@getppid  # the process

        # ── Other programs: they run without the test's conditions ──
        ambient usr:c:objc(cs)NSTask*  # runs another program: Foundation's Process
        ambient usr:c:@F@posix_spawn*  # the same
        ambient usr:c:@F@system  # the same

        """#
}
