// SemelCIndexStore.h
// SemelSwift
//
// The part of libIndexStore's C interface that `SwiftCompiler` reads a call graph through
// (B-172), and a loader that finds each function in the library at run time.
//
// The library ships in every Apple toolchain, beside swiftc, and its header does not: so the
// declarations below are a subset of LLVM's `clang/include/indexstore/indexstore.h`, copied
// as they stand. A header rather than Swift declarations because nearly every function
// returns `indexstore_string_ref_t`, a struct by value, which a Swift `@convention(c)` type
// cannot spell. Loaded with `dlopen` rather than linked, so that nothing here names a
// toolchain's path at build time, and a compile that does not ask for calls never loads it.
//
// Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
// See https://llvm.org/LICENSE.txt for license information.
// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

#ifndef SEMEL_CINDEXSTORE_H
#define SEMEL_CINDEXSTORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// The table's fields are `_Nonnull` and nothing else is marked: what the library hands back
// may be NULL, as LLVM's own header leaves it. Clang asks for every pointer in a header to be
// marked once one is, which would say something of these that is not so.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"

// MARK: - From indexstore.h

typedef void *indexstore_error_t;

typedef struct {
    const char *data;
    size_t length;
} indexstore_string_ref_t;

typedef void *indexstore_t;
typedef void *indexstore_unit_reader_t;
typedef void *indexstore_unit_dependency_t;
typedef void *indexstore_record_reader_t;
typedef void *indexstore_occurrence_t;
typedef void *indexstore_symbol_t;
typedef void *indexstore_symbol_relation_t;

typedef enum {
    INDEXSTORE_UNIT_DEPENDENCY_UNIT = 1,
    INDEXSTORE_UNIT_DEPENDENCY_RECORD = 2,
    INDEXSTORE_UNIT_DEPENDENCY_FILE = 3,
} indexstore_unit_dependency_kind_t;

// MARK: - The functions, as pointers

/// Every function this package calls, found by name in the library by `semel_indexstore_load`.
/// Each is `_Nonnull`: the loader hands back a table only when it found every one.
typedef struct {
    const char *(* _Nonnull error_get_description)(indexstore_error_t);
    void (* _Nonnull error_dispose)(indexstore_error_t);

    indexstore_t (* _Nonnull store_create)(const char *store_path, indexstore_error_t *error);
    void (* _Nonnull store_dispose)(indexstore_t);
    bool (* _Nonnull store_units_apply_f)(indexstore_t, unsigned sorted, void *context,
                                          bool (*applier)(void *context, indexstore_string_ref_t unit_name));

    indexstore_unit_reader_t (* _Nonnull unit_reader_create)(indexstore_t store, const char *unit_name,
                                                             indexstore_error_t *error);
    void (* _Nonnull unit_reader_dispose)(indexstore_unit_reader_t);
    indexstore_string_ref_t (* _Nonnull unit_reader_get_module_name)(indexstore_unit_reader_t);
    bool (* _Nonnull unit_reader_is_system_unit)(indexstore_unit_reader_t);
    bool (* _Nonnull unit_reader_is_module_unit)(indexstore_unit_reader_t);
    bool (* _Nonnull unit_reader_dependencies_apply_f)(indexstore_unit_reader_t, void *context,
                                                       bool (*applier)(void *context, indexstore_unit_dependency_t));

    indexstore_unit_dependency_kind_t (* _Nonnull unit_dependency_get_kind)(indexstore_unit_dependency_t);
    indexstore_string_ref_t (* _Nonnull unit_dependency_get_name)(indexstore_unit_dependency_t);

    indexstore_record_reader_t (* _Nonnull record_reader_create)(indexstore_t store, const char *record_name,
                                                                 indexstore_error_t *error);
    void (* _Nonnull record_reader_dispose)(indexstore_record_reader_t);
    bool (* _Nonnull record_reader_occurrences_apply_f)(indexstore_record_reader_t, void *context,
                                                        bool (*applier)(void *context, indexstore_occurrence_t));

    indexstore_symbol_t (* _Nonnull occurrence_get_symbol)(indexstore_occurrence_t);
    uint64_t (* _Nonnull occurrence_get_roles)(indexstore_occurrence_t);
    bool (* _Nonnull occurrence_relations_apply_f)(indexstore_occurrence_t, void *context,
                                                   bool (*applier)(void *context, indexstore_symbol_relation_t));

    // `indexstore_symbol_kind_t` and `indexstore_symbol_subkind_t`, enums of C's `int` size.
    int (* _Nonnull symbol_get_kind)(indexstore_symbol_t);
    int (* _Nonnull symbol_get_subkind)(indexstore_symbol_t);
    indexstore_string_ref_t (* _Nonnull symbol_get_name)(indexstore_symbol_t);
    indexstore_string_ref_t (* _Nonnull symbol_get_usr)(indexstore_symbol_t);

    uint64_t (* _Nonnull symbol_relation_get_roles)(indexstore_symbol_relation_t);
    indexstore_symbol_t (* _Nonnull symbol_relation_get_symbol)(indexstore_symbol_relation_t);
} semel_indexstore_functions_t;

/// Opens the library at `path` and finds every function in it: the table, which lives as
/// long as the process does, or NULL with `*failure` set to what went wrong — `dlerror`'s
/// text, or the name of the function the library lacks — valid until the next call. The
/// library is never closed.
const semel_indexstore_functions_t *semel_indexstore_load(const char *path, const char **failure);

// MARK: - The Swift runtime's demangler

/// Exported by the Swift runtime every Swift program links (`swift/Runtime/Demangle.h`):
/// the readable form of `mangled_name`, malloc'd, or NULL when it is not a Swift mangled
/// name. With no buffer given, the result is the caller's to free. Declared here rather
/// than through `@_silgen_name`, which would call a C function with Swift's convention.
char *swift_demangle(const char *mangled_name, size_t mangled_name_length, char *output_buffer,
                     size_t *output_buffer_size, uint32_t flags);

#pragma clang diagnostic pop

#endif
