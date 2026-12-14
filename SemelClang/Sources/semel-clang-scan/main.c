//
//  main.c
//  semel-clang-scan
//
//  semel-clang-scan <libclang> <output> <clang> [arguments…]
//
//  Scans one clang command line for the clang modules it imports, with the dependency
//  scanner in the toolchain's libclang, and writes what the scanner found to <output> as
//  JSON: per module its name, the module map that defines it, its file dependencies, the
//  modules it imports and its complete `-cc1` command; for the source, the modules it imports directly and the files
//  it reads (#276, ClangModuleScanner).
//
//  Why a program and not libclang loaded into the server, as the Swift compiler's
//  libIndexStore is: the scanner is an experimental API, and a crash in it should fail one
//  node, not the engine. Why not `clang-scan-deps`: Xcode ships none; the scanner is in
//  libclang as `clang_experimental_DependencyScanner*` and `clang_experimental_DepGraph*`,
//  the API Xcode's own build system calls. The functions carry version suffixes that move
//  between releases, so each is looked up by name and a missing one fails naming it.
//
//  What it writes never names the folder it ran in: every path below the working
//  directory is made relative, which is what the sandbox a tool runs in is (ToolSandbox).
//  The `.pcm` each module is to be built to is `explicit-modules/<Name>.pcm`, answered to
//  the scanner's output callback, so a module's command names its dependencies by those
//  paths. A module reached in two contexts would need two files of one name, and is an
//  error naming it. clang's context hash is left out: it names the folder (the design's
//  finding 4).
//
//  Exit status: 0 with the scan written; 1 with the scanner's diagnostics on stderr when
//  the source does not scan; 64 and above for a run that never reached the scanner.
//
//  Semel ships it beside its executables and keys every scan by its bytes
//  (ShippedBinary.clangScanner).
//

#include <dlfcn.h>
#include <limits.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum {
    exitScanFailed  = 1,
    exitUsage       = 64,
    exitNoInput     = 66,
    exitUnavailable = 69,
    exitSoftware    = 70,
    exitCannotWrite = 73,
};

// MARK: - libclang's types, as its headers declare them

typedef void *ServiceOptions;
typedef void *Service;
typedef void *Worker;
typedef void *ScanSettings;
typedef void *DepGraph;
typedef void *DepGraphModule;
typedef void *DiagnosticSet;
typedef void *Diagnostic;

typedef struct {
    const void *data;
    unsigned privateFlags;
} ClangString;

typedef struct {
    const char **strings;
    size_t count;
} ClangStringArray;

/// `CXDependencyMode_Full`: modules and their commands, not a flat list of files.
static const int dependencyModeFull = 1;
/// `CXOutputKind_ModuleFile`: the callback is asked where a module's `.pcm` goes.
static const int outputKindModuleFile = 0;

typedef size_t (*ModuleLookupOutput)(void *context, const char *moduleName, const char *contextHash,
                                     int kind, char *output, size_t maximumLength);

// MARK: - The functions, found by name

static struct {
    ServiceOptions (*serviceOptionsCreate)(void);
    void (*serviceOptionsSetDependencyMode)(ServiceOptions, int);
    void (*serviceOptionsDispose)(ServiceOptions);
    Service (*serviceCreate)(ServiceOptions);
    void (*serviceDispose)(Service);
    Worker (*workerCreate)(Service);
    void (*workerDispose)(Worker);
    ScanSettings (*scanSettingsCreate)(int, const char *const *, const char *, const char *, void *, ModuleLookupOutput);
    void (*scanSettingsDispose)(ScanSettings);
    int (*workerGetDepGraph)(Worker, ScanSettings, DepGraph *);
    void (*depGraphDispose)(DepGraph);
    size_t (*depGraphGetNumModules)(DepGraph);
    DepGraphModule (*depGraphGetModuleTopological)(DepGraph, size_t);
    ClangStringArray (*depGraphGetTUFileDeps)(DepGraph);
    ClangStringArray (*depGraphGetTUModuleDeps)(DepGraph);
    DiagnosticSet (*depGraphGetDiagnostics)(DepGraph);
    void (*moduleDispose)(DepGraphModule);
    const char *(*moduleGetName)(DepGraphModule);
    const char *(*moduleGetModuleMapPath)(DepGraphModule);
    ClangStringArray (*moduleGetFileDeps)(DepGraphModule);
    ClangStringArray (*moduleGetModuleDeps)(DepGraphModule);
    ClangStringArray (*moduleGetBuildArguments)(DepGraphModule);
    unsigned (*numDiagnosticsInSet)(DiagnosticSet);
    Diagnostic (*diagnosticInSet)(DiagnosticSet, unsigned);
    unsigned (*defaultDiagnosticDisplayOptions)(void);
    ClangString (*formatDiagnostic)(Diagnostic, unsigned);
    void (*disposeDiagnostic)(Diagnostic);
    void (*disposeDiagnosticSet)(DiagnosticSet);
    const char *(*getCString)(ClangString);
    void (*disposeString)(ClangString);
} api;

/// `name` out of `library`, or NULL with the missing name on stderr.
static void *lookUp(void *library, const char *name, bool *missing) {
    void *function = dlsym(library, name);
    if (function == NULL) {
        fprintf(stderr, "semel-clang-scan: the toolchain's libclang has no %s\n", name);
        *missing = true;
    }
    return function;
}

#define LOOK_UP(field, name) (*(void **)&api.field = lookUp(library, name, &missing))

/// Every function the scan calls, or false having named each one libclang lacks.
static bool loadFunctions(void *library) {
    bool missing = false;
    LOOK_UP(serviceOptionsCreate,            "clang_experimental_DependencyScannerServiceOptions_create");
    LOOK_UP(serviceOptionsSetDependencyMode, "clang_experimental_DependencyScannerServiceOptions_setDependencyMode");
    LOOK_UP(serviceOptionsDispose,           "clang_experimental_DependencyScannerServiceOptions_dispose");
    LOOK_UP(serviceCreate,                   "clang_experimental_DependencyScannerService_create_v1");
    LOOK_UP(serviceDispose,                  "clang_experimental_DependencyScannerService_dispose_v0");
    LOOK_UP(workerCreate,                    "clang_experimental_DependencyScannerWorker_create_v0");
    LOOK_UP(workerDispose,                   "clang_experimental_DependencyScannerWorker_dispose_v0");
    LOOK_UP(scanSettingsCreate,              "clang_experimental_DependencyScannerWorkerScanSettings_create");
    LOOK_UP(scanSettingsDispose,             "clang_experimental_DependencyScannerWorkerScanSettings_dispose");
    LOOK_UP(workerGetDepGraph,               "clang_experimental_DependencyScannerWorker_getDepGraph");
    LOOK_UP(depGraphDispose,                 "clang_experimental_DepGraph_dispose");
    LOOK_UP(depGraphGetNumModules,           "clang_experimental_DepGraph_getNumModules");
    LOOK_UP(depGraphGetModuleTopological,    "clang_experimental_DepGraph_getModuleTopological");
    LOOK_UP(depGraphGetTUFileDeps,           "clang_experimental_DepGraph_getTUFileDeps");
    LOOK_UP(depGraphGetTUModuleDeps,         "clang_experimental_DepGraph_getTUModuleDeps");
    LOOK_UP(depGraphGetDiagnostics,          "clang_experimental_DepGraph_getDiagnostics");
    LOOK_UP(moduleDispose,                   "clang_experimental_DepGraphModule_dispose");
    LOOK_UP(moduleGetName,                   "clang_experimental_DepGraphModule_getName");
    LOOK_UP(moduleGetModuleMapPath,          "clang_experimental_DepGraphModule_getModuleMapPath");
    LOOK_UP(moduleGetFileDeps,               "clang_experimental_DepGraphModule_getFileDeps");
    LOOK_UP(moduleGetModuleDeps,             "clang_experimental_DepGraphModule_getModuleDeps");
    LOOK_UP(moduleGetBuildArguments,         "clang_experimental_DepGraphModule_getBuildArguments");
    LOOK_UP(numDiagnosticsInSet,             "clang_getNumDiagnosticsInSet");
    LOOK_UP(diagnosticInSet,                 "clang_getDiagnosticInSet");
    LOOK_UP(defaultDiagnosticDisplayOptions, "clang_defaultDiagnosticDisplayOptions");
    LOOK_UP(formatDiagnostic,                "clang_formatDiagnostic");
    LOOK_UP(disposeDiagnostic,               "clang_disposeDiagnostic");
    LOOK_UP(disposeDiagnosticSet,            "clang_disposeDiagnosticSet");
    LOOK_UP(getCString,                      "clang_getCString");
    LOOK_UP(disposeString,                   "clang_disposeString");
    return !missing;
}

// MARK: - Paths below the working directory

/// The working directory by both names macOS gives a temporary folder, `/private/var/…` and
/// `/var/…`; the second is empty when the first has no `/private` in front.
static char workingDirectory[PATH_MAX];
static char unprivateWorkingDirectory[PATH_MAX];

/// The folder every module's `.pcm` is named under, in the sandbox the module is built in.
static const char *const pcmFolder = "explicit-modules";

/// `text` with every mention of the working directory taken out: `<dir>/x` is `x`, and
/// `<dir>` on its own is `.`. Allocated; the caller frees it.
static char *relativised(const char *text) {
    size_t capacity = strlen(text) + 2;
    char *result = malloc(capacity);
    if (result == NULL) {
        exit(exitSoftware);
    }
    size_t written = 0;
    const char *cursor = text;
    while (*cursor != '\0') {
        const char *folders[] = { workingDirectory, unprivateWorkingDirectory };
        size_t matched = 0;
        for (int index = 0; index < 2; index += 1) {
            size_t length = strlen(folders[index]);
            if (length > 0 && strncmp(cursor, folders[index], length) == 0
                && (cursor[length] == '/' || cursor[length] == '\0' || cursor[length] == ':' || cursor[length] == ' ')) {
                matched = length;
                break;
            }
        }
        if (matched == 0) {
            result[written++] = *cursor++;
            continue;
        }
        cursor += matched;
        if (*cursor == '/') {
            cursor += 1;
            continue;
        }
        result[written++] = '.';
    }
    result[written] = '\0';
    return result;
}

// MARK: - JSON

/// A string libclang hands back, as JSON; one it hands back as NULL is written as "".
static void writeString(FILE *output, const char *text) {
    char *relative = relativised(text == NULL ? "" : text);
    fputc('"', output);
    for (const unsigned char *cursor = (const unsigned char *)relative; *cursor != '\0'; cursor += 1) {
        switch (*cursor) {
        case '"':  fputs("\\\"", output); break;
        case '\\': fputs("\\\\", output); break;
        case '\n': fputs("\\n", output);  break;
        case '\r': fputs("\\r", output);  break;
        case '\t': fputs("\\t", output);  break;
        default:
            if (*cursor < 0x20) {
                fprintf(output, "\\u%04x", *cursor);
                break;
            }
            fputc(*cursor, output);
        }
    }
    fputc('"', output);
    free(relative);
}

/// A module dependency as the scanner names it, `<Name>:<context hash>`, written by name.
static void writeModuleName(FILE *output, const char *moduleID) {
    const char *colon = strrchr(moduleID, ':');
    size_t length = colon == NULL ? strlen(moduleID) : (size_t)(colon - moduleID);
    char *name = strndup(moduleID, length);
    if (name == NULL) {
        exit(exitSoftware);
    }
    writeString(output, name);
    free(name);
}

static void writeArray(FILE *output, ClangStringArray array, bool asModuleNames) {
    fputc('[', output);
    for (size_t index = 0; index < array.count; index += 1) {
        if (index > 0) {
            fputc(',', output);
        }
        if (asModuleNames) {
            writeModuleName(output, array.strings[index]);
            continue;
        }
        writeString(output, array.strings[index]);
    }
    fputc(']', output);
}

// MARK: - The scan

/// The scanner's question, where a module's `.pcm` goes: `explicit-modules/<Name>.pcm`,
/// relative, so the command that builds it and every command that loads it name it alike.
/// Any other output — a dependency file, diagnostics — is not asked for and is answered
/// with nothing.
static size_t moduleOutput(void *context, const char *moduleName, const char *contextHash,
                           int kind, char *output, size_t maximumLength) {
    (void)context;
    (void)contextHash;
    if (kind != outputKindModuleFile) {
        return 0;
    }
    int length = snprintf(output, maximumLength, "%s/%s.pcm", pcmFolder, moduleName);
    return length < 0 ? 0 : (size_t)length;
}

/// The scanner's diagnostics on stderr, relativised.
static void reportDiagnostics(DepGraph graph) {
    if (graph == NULL) {
        return;
    }
    DiagnosticSet diagnostics = api.depGraphGetDiagnostics(graph);
    if (diagnostics == NULL) {
        return;
    }
    unsigned options = api.defaultDiagnosticDisplayOptions();
    for (unsigned index = 0; index < api.numDiagnosticsInSet(diagnostics); index += 1) {
        Diagnostic diagnostic = api.diagnosticInSet(diagnostics, index);
        ClangString formatted = api.formatDiagnostic(diagnostic, options);
        const char *text = api.getCString(formatted);
        char *relative = relativised(text == NULL ? "semel-clang-scan: libclang gave a diagnostic with no text" : text);
        fprintf(stderr, "%s\n", relative);
        free(relative);
        api.disposeString(formatted);
        api.disposeDiagnostic(diagnostic);
    }
    api.disposeDiagnosticSet(diagnostics);
}

/// Whether two modules of the graph share a name, which one file per name cannot hold, or
/// one has none; either is reported.
static bool reachesOneNameTwice(DepGraph graph, size_t moduleCount) {
    for (size_t first = 0; first < moduleCount; first += 1) {
        DepGraphModule module = api.depGraphGetModuleTopological(graph, first);
        const char *name = api.moduleGetName(module);
        if (name == NULL) {
            fprintf(stderr, "semel-clang-scan: libclang gave module %zu of the scan no name\n", first);
            api.moduleDispose(module);
            return true;
        }
        for (size_t second = first + 1; second < moduleCount; second += 1) {
            DepGraphModule other = api.depGraphGetModuleTopological(graph, second);
            const char *otherName = api.moduleGetName(other);
            bool same = otherName != NULL && strcmp(name, otherName) == 0;
            api.moduleDispose(other);
            if (same) {
                fprintf(stderr, "semel-clang-scan: the module %s is reached in two contexts, "
                                "which one explicit build of it cannot serve\n", name);
                api.moduleDispose(module);
                return true;
            }
        }
        api.moduleDispose(module);
    }
    return false;
}

static void writeScan(FILE *output, DepGraph graph, size_t moduleCount) {
    fputs("{\"modules\":[", output);
    for (size_t index = 0; index < moduleCount; index += 1) {
        DepGraphModule module = api.depGraphGetModuleTopological(graph, index);
        if (index > 0) {
            fputc(',', output);
        }
        fputs("{\"name\":", output);
        writeString(output, api.moduleGetName(module));
        const char *moduleMap = api.moduleGetModuleMapPath(module);
        fputs(",\"moduleMap\":", output);
        writeString(output, moduleMap == NULL ? "" : moduleMap);
        fputs(",\"arguments\":", output);
        writeArray(output, api.moduleGetBuildArguments(module), false);
        fputs(",\"dependencies\":", output);
        writeArray(output, api.moduleGetModuleDeps(module), true);
        fputs(",\"files\":", output);
        writeArray(output, api.moduleGetFileDeps(module), false);
        fputc('}', output);
        api.moduleDispose(module);
    }
    fputs("],\"imports\":", output);
    writeArray(output, api.depGraphGetTUModuleDeps(graph), true);
    fputs(",\"files\":", output);
    writeArray(output, api.depGraphGetTUFileDeps(graph), false);
    fputs("}\n", output);
}

int main(int argc, const char *argv[]) {
    if (argc < 4) {
        fprintf(stderr, "usage: semel-clang-scan <libclang> <output> <clang> [arguments...]\n");
        return exitUsage;
    }
    const char *libraryPath = argv[1];
    const char *outputPath  = argv[2];

    if (getcwd(workingDirectory, sizeof(workingDirectory)) == NULL) {
        perror("semel-clang-scan: working directory");
        return exitSoftware;
    }
    const char *privatePrefix = "/private/";
    if (strncmp(workingDirectory, privatePrefix, strlen(privatePrefix)) == 0) {
        snprintf(unprivateWorkingDirectory, sizeof(unprivateWorkingDirectory), "%s",
                 workingDirectory + strlen("/private"));
    }

    void *library = dlopen(libraryPath, RTLD_NOW | RTLD_LOCAL);
    if (library == NULL) {
        fprintf(stderr, "semel-clang-scan: %s\n", dlerror());
        return exitNoInput;
    }
    if (!loadFunctions(library)) {
        return exitUnavailable;
    }

    ServiceOptions options = api.serviceOptionsCreate();
    if (options == NULL) {
        fprintf(stderr, "semel-clang-scan: clang_experimental_DependencyScannerServiceOptions_create returned nothing\n");
        return exitSoftware;
    }
    api.serviceOptionsSetDependencyMode(options, dependencyModeFull);
    Service service = api.serviceCreate(options);
    api.serviceOptionsDispose(options);
    if (service == NULL) {
        fprintf(stderr, "semel-clang-scan: clang_experimental_DependencyScannerService_create_v1 returned nothing\n");
        return exitSoftware;
    }
    Worker worker = api.workerCreate(service);
    if (worker == NULL) {
        fprintf(stderr, "semel-clang-scan: clang_experimental_DependencyScannerWorker_create_v0 returned nothing\n");
        api.serviceDispose(service);
        return exitSoftware;
    }

    ScanSettings settings = api.scanSettingsCreate(argc - 3, argv + 3, NULL, workingDirectory, NULL, moduleOutput);
    if (settings == NULL) {
        fprintf(stderr, "semel-clang-scan: clang_experimental_DependencyScannerWorkerScanSettings_create returned nothing\n");
        api.workerDispose(worker);
        api.serviceDispose(service);
        return exitSoftware;
    }
    DepGraph graph = NULL;
    int status = api.workerGetDepGraph(worker, settings, &graph);
    api.scanSettingsDispose(settings);

    int exitStatus = 0;
    if (status != 0 || graph == NULL) {
        reportDiagnostics(graph);
        fprintf(stderr, "semel-clang-scan: the scan failed (libclang error %d)\n", status);
        exitStatus = exitScanFailed;
    }
    size_t moduleCount = exitStatus == 0 ? api.depGraphGetNumModules(graph) : 0;
    if (exitStatus == 0 && reachesOneNameTwice(graph, moduleCount)) {
        exitStatus = exitScanFailed;
    }
    if (exitStatus == 0) {
        FILE *output = fopen(outputPath, "w");
        if (output == NULL) {
            perror("semel-clang-scan: output");
            exitStatus = exitCannotWrite;
        }
        if (output != NULL) {
            writeScan(output, graph, moduleCount);
            if (fclose(output) != 0) {
                perror("semel-clang-scan: output");
                exitStatus = exitCannotWrite;
            }
        }
    }

    if (graph != NULL) {
        api.depGraphDispose(graph);
    }
    api.workerDispose(worker);
    api.serviceDispose(service);
    return exitStatus;
}
