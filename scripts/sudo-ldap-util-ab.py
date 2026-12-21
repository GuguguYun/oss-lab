#!/usr/bin/env python3
"""Pull sudo_ldap_value_len() and sudo_ldap_value_cat() out of a sudo tree's
plugins/sudoers/ldap_util.c and write a standalone C file that sweeps
sudo_ldap_value_cat() over buffer sizes, existing contents and values.
usage: sudo-ldap-util-ab.py <sudo-tree> <out.c>"""
import re, sys

src = open(sys.argv[1] + "/plugins/sudoers/ldap_util.c").read()
funcs = []
for name in ("sudo_ldap_value_len", "sudo_ldap_value_cat"):
    m = re.search(r"^size_t\n%s\(.*?^\}\n" % name, src, re.S | re.M)
    if not m:
        sys.exit("cannot find " + name)
    funcs.append(m.group(0))

driver = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

size_t sudo_ldap_value_len(const char *value);
size_t sudo_ldap_value_cat(char * restrict dst, const char * restrict src, size_t size);

%s

static void escape(const char *s, char *out)
{
    for (; *s; s++) {
        switch (*s) {
        case '\\': strcpy(out, "\\5c"); out += 3; break;
        case '(': strcpy(out, "\\28"); out += 3; break;
        case ')': strcpy(out, "\\29"); out += 3; break;
        case '*': strcpy(out, "\\2a"); out += 3; break;
        default: *out++ = *s;
        }
    }
    *out = '\0';
}

int main(void)
{
    static const char *values[] = { "", "a", "ab", "abc", "*", "**", "a*", "*a",
        "(x)", "a\\b", "ne***", "*()\\", "abcdefgh", "a*b*c*d" };
    static const char *prefixes[] = { "", "p", "(sudoUser=+" };
    unsigned long calls = 0, unterminated = 0, silent = 0, wrongret = 0;
    size_t i, j, size;

    for (i = 0; i < sizeof(values) / sizeof(values[0]); i++) {
        for (j = 0; j < sizeof(prefixes) / sizeof(prefixes[0]); j++) {
            for (size = 1; size <= 32; size++) {
                char want[256], full[256];
                size_t plen = strlen(prefixes[j]), ret;
                char *dst;

                if (plen >= size)
                    continue;
                dst = malloc(size);
                memcpy(dst, prefixes[j], plen + 1);
                ret = sudo_ldap_value_cat(dst, values[i], size);
                calls++;
                if (memchr(dst, '\0', size) == NULL)
                    unterminated++;
                escape(values[i], want);
                snprintf(full, sizeof(full), "%%s%%s", prefixes[j], want);
                if (ret != strlen(full))
                    wrongret++;
                if (ret < size && strncmp(dst, full, size) != 0)
                    silent++;
                free(dst);
            }
        }
    }
    printf("calls %%lu unterminated %%lu return-not-escaped-length %%lu "
        "return<size-but-value-cut %%lu\n", calls, unterminated, wrongret, silent);
    return 0;
}
'''
open(sys.argv[2], "w").write(driver % "\n".join(funcs))
