// SemelCIndexStore.c
// SemelSwift
//
// Finds libIndexStore's functions by name: see SemelCIndexStore.h for why the library is
// loaded rather than linked.

#include "SemelCIndexStore.h"

#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>

static char semel_indexstore_load_failure[512];

// One function by its name into the table's field, or the load fails naming it.
#define SEMEL_INDEXSTORE_FIND(field, symbol)                                                    \
    do {                                                                                        \
        void *found = dlsym(library, symbol);                                                   \
        if (found == NULL) {                                                                    \
            snprintf(semel_indexstore_load_failure, sizeof(semel_indexstore_load_failure),      \
                     "%s has no %s", path, symbol);                                             \
            *failure = semel_indexstore_load_failure;                                           \
            free(table);                                                                        \
            return NULL;                                                                        \
        }                                                                                       \
        *(void **)(&table->field) = found;                                                      \
    } while (0)

const semel_indexstore_functions_t *semel_indexstore_load(const char *path, const char **failure) {
    void *library = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (library == NULL) {
        const char *reason = dlerror();
        snprintf(semel_indexstore_load_failure, sizeof(semel_indexstore_load_failure), "%s",
                 reason != NULL ? reason : "dlopen failed");
        *failure = semel_indexstore_load_failure;
        return NULL;
    }
    semel_indexstore_functions_t *table = calloc(1, sizeof(semel_indexstore_functions_t));
    if (table == NULL) {
        *failure = "out of memory";
        return NULL;
    }
    SEMEL_INDEXSTORE_FIND(error_get_description, "indexstore_error_get_description");
    SEMEL_INDEXSTORE_FIND(error_dispose, "indexstore_error_dispose");
    SEMEL_INDEXSTORE_FIND(store_create, "indexstore_store_create");
    SEMEL_INDEXSTORE_FIND(store_dispose, "indexstore_store_dispose");
    SEMEL_INDEXSTORE_FIND(store_units_apply_f, "indexstore_store_units_apply_f");
    SEMEL_INDEXSTORE_FIND(unit_reader_create, "indexstore_unit_reader_create");
    SEMEL_INDEXSTORE_FIND(unit_reader_dispose, "indexstore_unit_reader_dispose");
    SEMEL_INDEXSTORE_FIND(unit_reader_get_module_name, "indexstore_unit_reader_get_module_name");
    SEMEL_INDEXSTORE_FIND(unit_reader_is_system_unit, "indexstore_unit_reader_is_system_unit");
    SEMEL_INDEXSTORE_FIND(unit_reader_is_module_unit, "indexstore_unit_reader_is_module_unit");
    SEMEL_INDEXSTORE_FIND(unit_reader_dependencies_apply_f, "indexstore_unit_reader_dependencies_apply_f");
    SEMEL_INDEXSTORE_FIND(unit_dependency_get_kind, "indexstore_unit_dependency_get_kind");
    SEMEL_INDEXSTORE_FIND(unit_dependency_get_name, "indexstore_unit_dependency_get_name");
    SEMEL_INDEXSTORE_FIND(record_reader_create, "indexstore_record_reader_create");
    SEMEL_INDEXSTORE_FIND(record_reader_dispose, "indexstore_record_reader_dispose");
    SEMEL_INDEXSTORE_FIND(record_reader_occurrences_apply_f, "indexstore_record_reader_occurrences_apply_f");
    SEMEL_INDEXSTORE_FIND(occurrence_get_symbol, "indexstore_occurrence_get_symbol");
    SEMEL_INDEXSTORE_FIND(occurrence_get_roles, "indexstore_occurrence_get_roles");
    SEMEL_INDEXSTORE_FIND(occurrence_relations_apply_f, "indexstore_occurrence_relations_apply_f");
    SEMEL_INDEXSTORE_FIND(symbol_get_kind, "indexstore_symbol_get_kind");
    SEMEL_INDEXSTORE_FIND(symbol_get_subkind, "indexstore_symbol_get_subkind");
    SEMEL_INDEXSTORE_FIND(symbol_get_name, "indexstore_symbol_get_name");
    SEMEL_INDEXSTORE_FIND(symbol_get_usr, "indexstore_symbol_get_usr");
    SEMEL_INDEXSTORE_FIND(symbol_relation_get_roles, "indexstore_symbol_relation_get_roles");
    SEMEL_INDEXSTORE_FIND(symbol_relation_get_symbol, "indexstore_symbol_relation_get_symbol");
    return table;
}
