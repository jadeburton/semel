//
//  main.c
//  semel-confine
//
//  semel-confine [-t <seconds>] (-p <profile> | -f <profile-file>) [-D <name>=<value>]… <program> [arguments…]
//
//  Applies a sandbox profile to itself, with the parameters named by -D, and becomes
//  <program>, keeping the environment whole: the arguments of `sandbox-exec`, which it
//  stands in for (ToolSandbox.confinementProfile, LocalFileSystemTool). With -t, an alarm
//  ends the run after <seconds>.
//
//  Why not `sandbox-exec`: it is a protected system program, so macOS strips the DYLD_*
//  variables from it and from everything it starts, and the library a test run is given
//  its locale and clock by (SemelTestConditions, inserted with DYLD_INSERT_LIBRARIES)
//  would never load. `/usr/bin/env` and `/usr/bin/timeout` are protected too, hence the
//  time limit here rather than in `timeout`. This program is not protected, so the
//  variables reach the tool. sandbox_init_with_parameters is the call `sandbox-exec`
//  makes; it is not in a public header, hence the declaration below. Its parameters are
//  one array of names and values in turn, ended by NULL.
//
//  Semel ships it beside its executables and keys every confined tool's run by its bytes
//  (ShippedBinary.confiningLauncher).
//

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int sandbox_init_with_parameters(const char *profile, uint64_t flags, const char *const parameters[], char **errorBuffer);

enum {
    exitUsage       = 64,
    exitNoInput     = 66,
    exitUnavailable = 69,
    exitSoftware    = 70,
    profileCapacity = 1 << 16,
};

static int usage(void) {
    fprintf(stderr, "usage: semel-confine [-t <seconds>] (-p <profile> | -f <profile-file>) [-D <name>=<value>]... <program> [arguments...]\n");
    return exitUsage;
}

/// The profile in the file at `path`, or NULL with the reason on stderr.
static char *readProfile(const char *path) {
    FILE *profileFile = fopen(path, "r");
    if (profileFile == NULL) {
        perror("semel-confine: profile");
        return NULL;
    }
    static char profile[profileCapacity];
    size_t length = fread(profile, 1, sizeof(profile) - 1, profileFile);
    int complete = feof(profileFile);
    fclose(profileFile);
    if (!complete) {
        fprintf(stderr, "semel-confine: the profile %s is longer than %d bytes\n", path, profileCapacity - 1);
        return NULL;
    }
    profile[length] = '\0';
    return profile;
}

int main(int argumentCount, char *arguments[]) {
    const char *profile = NULL;
    unsigned seconds = 0;
    // Every -D is two entries, a name and a value, and the list ends with NULL.
    const char **parameters = calloc((size_t)argumentCount * 2 + 1, sizeof(char *));
    if (parameters == NULL) {
        perror("semel-confine");
        return exitSoftware;
    }
    int parameterCount = 0;

    int index = 1;
    while (index + 1 < argumentCount && arguments[index][0] == '-') {
        const char *option = arguments[index];
        char *value = arguments[index + 1];
        index += 2;
        if (strcmp(option, "-p") == 0) {
            profile = value;
            continue;
        }
        if (strcmp(option, "-f") == 0) {
            profile = readProfile(value);
            if (profile == NULL) {
                return exitNoInput;
            }
            continue;
        }
        if (strcmp(option, "-t") == 0) {
            seconds = (unsigned)strtoul(value, NULL, 10);
            continue;
        }
        char *equals = strchr(value, '=');
        if (strcmp(option, "-D") != 0 || equals == NULL) {
            return usage();
        }
        *equals = '\0';
        parameters[parameterCount] = value;
        parameters[parameterCount + 1] = equals + 1;
        parameterCount += 2;
    }
    if (profile == NULL || index >= argumentCount) {
        return usage();
    }

    char *error = NULL;
    if (sandbox_init_with_parameters(profile, 0, parameters, &error) != 0) {
        fprintf(stderr, "semel-confine: %s\n", error ? error : "the profile was refused");
        return exitSoftware;
    }
    if (seconds > 0) {
        alarm(seconds);
    }
    execvp(arguments[index], arguments + index);
    perror("semel-confine: exec");
    return exitUnavailable;
}
