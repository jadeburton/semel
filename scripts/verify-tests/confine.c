//
//  confine.c
//  verify-tests
//
//  confine <seconds> <profile-file> <program> [arguments…]: applies a sandbox profile to
//  itself, sets an alarm that ends the run after <seconds>, and becomes <program>, keeping
//  the environment whole. The time limit is here, not in `timeout`, because
//  /usr/bin/timeout and /usr/bin/env are protected too and would strip the variables.
//
//  The node confines a tool with `sandbox-exec` (ToolSandbox.confiningProgram). The
//  verifier cannot: `sandbox-exec` is a protected system program, so macOS strips the
//  DYLD_* variables from it and from everything it starts, and the clock-shifting library
//  would never load. This program is not protected, so the variables reach the test
//  runner. sandbox_init_with_parameters is the call `sandbox-exec` makes; it is not in a
//  public header, hence the declaration below.
//

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

int sandbox_init_with_parameters(const char *profile, uint64_t flags, const char *const parameters[], char **errorBuffer);

int main(int argumentCount, char *arguments[]) {
    if (argumentCount < 4) {
        fprintf(stderr, "usage: confine <seconds> <profile-file> <program> [arguments…]\n");
        return 64;
    }
    FILE *profileFile = fopen(arguments[2], "r");
    if (profileFile == NULL) {
        perror("confine: profile");
        return 66;
    }
    static char profile[65536];
    size_t length = fread(profile, 1, sizeof(profile) - 1, profileFile);
    fclose(profileFile);
    profile[length] = '\0';

    const char *const parameters[] = { NULL };
    char *error = NULL;
    if (sandbox_init_with_parameters(profile, 0, parameters, &error) != 0) {
        fprintf(stderr, "confine: %s\n", error ? error : "the profile was refused");
        return 71;
    }
    alarm((unsigned)atoi(arguments[1]));
    execv(arguments[3], arguments + 3);
    perror("confine: exec");
    return 71;
}
