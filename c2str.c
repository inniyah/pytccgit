/* SPDX-FileCopyrightText: 2025-2026 Miriam Ruiz <miriam@debian.org>
 * SPDX-License-Identifier: LGPL-2.1-or-later OR MIT
 * Part of pytccgit: https://github.com/inniyah/pytccgit */
/* c2str.c — generate tccdefs_.h for inclusion inside: cstr_cat(cs, <here> ); */
#include <stdio.h>

static void emit_char(int c) {
    if (c == '\n') {
        fputs("\\n\"\n\"", stdout);  /* end line, newline, start next */
    } else if (c == '\\' || c == '\"') {
        putchar('\\'); putchar(c);    /* escape backslash and quote */
    } else {
        putchar(c);
    }
}

int main(int argc, char **argv) {
    if (argc != 2) {
        fprintf(stderr, "usage: %s <input.h>\n", argv[0]);
        return 1;
    }
    const char *inpath = argv[1];
    FILE *in = fopen(inpath, "r");
    if (!in) { perror(inpath); return 1; }

    /* Comment is fine; then immediately start the first quoted chunk */
    printf("/* auto-generated from %s */\n", inpath);
    putchar('"');                     /* OPEN first quote */

    int c;
    while ((c = fgetc(in)) != EOF) emit_char(c);

    puts("\"");                       /* CLOSE final quote (no semicolon) */
    fclose(in);
    return 0;
}
