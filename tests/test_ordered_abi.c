/* Independent dynamically linked ordered-cursor boundary checks.
 * The current public C API has no row insertion entry point. Populated
 * synthetic cases are independently verified by the relocated Terra suite.
 */
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "quarry.h"

int main(void) {
    quarry_db_t *db = quarry_open(":memory:");
    assert(db);
    assert(quarry_exec(db, "CREATE TABLE sample (id BIGINT, key BIGINT);") == QUARRY_OK);
    const char *valid[] = {
        "SELECT id FROM sample ORDER BY key;",
        "SELECT id FROM sample ORDER BY key DESC NULLS FIRST OFFSET 3;",
        "SELECT id FROM sample ORDER BY key LIMIT 0;",
        "SELECT id FROM sample ORDER BY key LIMIT 9223372036854775807;"
    };
    for (unsigned i = 0; i < sizeof(valid) / sizeof(valid[0]); ++i) {
        quarry_stmt_t *s = quarry_prepare(db, valid[i]);
        assert(s);
        assert(quarry_column_count(s) == 1);
        assert(quarry_step(s) == QUARRY_DONE);
        assert(quarry_step(s) == QUARRY_DONE);
        assert(quarry_column_is_null(s, 0) == 1);
        assert(quarry_column_int64(s, 0) == 0);
        assert(strcmp(quarry_column_text(s, 0), "") == 0);
        quarry_finalize(s);
    }
    const char *invalid[] = {
        "SELECT id FROM sample ORDER BY key LIMIT;",
        "SELECT id FROM sample ORDER BY key OFFSET;",
        "SELECT id FROM sample ORDER BY key LIMIT -1;",
        "SELECT id FROM sample ORDER BY key LIMIT 9223372036854775808;",
        "SELECT id FROM sample ORDER BY key OFFSET 1.5;",
        "SELECT id FROM sample ORDER BY missing;",
        "SELECT id FROM sample WHERE key > 0 ORDER BY key;"
    };
    for (unsigned i = 0; i < sizeof(invalid) / sizeof(invalid[0]); ++i) {
        assert(quarry_prepare(db, invalid[i]) == NULL);
    }
    quarry_close(db);
    puts("PASS: relocated shared-library C ABI, four valid empty ordered cursors and seven rejected bounds/queries");
    return 0;
}
