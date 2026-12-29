/*
 * Compiled non-root RootHide/Rootless Mach-O launcher for Personal Agent daemons
 * (adapted from owngoal-dev/codex packaging/codex.launcher.c).
 *
 * Why a compiled Mach-O instead of #!/bin/sh?
 * Under RootHide, XNU/launchd cannot directly resolve virtual /bin/sh shebangs
 * for non-vroot processes. This launcher resolves the active randomized .jbroot
 * via libroot_get_jbroot_prefix() or the sibling .jbroot symlink, configures
 * PATH/HOME/TMPDIR/SSL_CERT_FILE, enforces non-root execution (UID != 0),
 * and execv()s the target Swift daemon binary.
 */
#include <dlfcn.h>
#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifndef PA_PROGRAM
#define PA_PROGRAM "agentd"
#endif

#ifndef PA_STATIC_PREFIX
#define PA_STATIC_PREFIX ""
#endif

typedef const char *(*libroot_prefix_fn)(void);

static int join_path(char output[PATH_MAX], const char *prefix, const char *suffix) {
    int n = snprintf(output, PATH_MAX, "%s%s", prefix, suffix);
    return n > 0 && n < PATH_MAX;
}

static void trim_trailing_slashes(char *path) {
    size_t len = strlen(path);
    while (len > 1 && path[len - 1] == '/') {
        path[--len] = '\0';
    }
}

static const char *resolve_bootstrap_prefix(const char *argv0) {
    static char resolved[PATH_MAX];
    const char *configured = PA_STATIC_PREFIX;
    if (configured[0] != '\0') {
        snprintf(resolved, sizeof(resolved), "%s", configured);
        trim_trailing_slashes(resolved);
        return resolved;
    }

    /* Layer 1: RootHide libroot dynamic symbol lookup */
    void *handle = dlopen("@executable_path/../../lib/libroot.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        handle = dlopen("@executable_path/../lib/libroot.dylib", RTLD_NOW | RTLD_LOCAL);
    }
    if (handle) {
        libroot_prefix_fn get_prefix = (libroot_prefix_fn)dlsym(handle, "libroot_get_jbroot_prefix");
        if (get_prefix) {
            const char *prefix = get_prefix();
            if (prefix && prefix[0] == '/') {
                snprintf(resolved, sizeof(resolved), "%s", prefix);
                trim_trailing_slashes(resolved);
                dlclose(handle);
                return resolved;
            }
        }
        dlclose(handle);
    }

    /* Layer 2: RootHide official sibling .jbroot symlink */
    if (argv0 && argv0[0] != '\0') {
        char exe_real[PATH_MAX];
        if (realpath(argv0, exe_real) != NULL) {
            char *slash = strrchr(exe_real, '/');
            if (slash) {
                *slash = '\0';
                char marker[PATH_MAX];
                if (join_path(marker, exe_real, "/.jbroot") && realpath(marker, resolved) != NULL) {
                    trim_trailing_slashes(resolved);
                    return resolved;
                }
            }
        }
    }

    /* Layer 3: Explicit environment fallback */
    const char *env_root = getenv("PERSONAL_AGENT_BOOTSTRAP_ROOT");
    if (env_root && env_root[0] == '/') {
        snprintf(resolved, sizeof(resolved), "%s", env_root);
        trim_trailing_slashes(resolved);
        return resolved;
    }

    return NULL;
}

static void configure_environment(const char *prefix) {
    setenv("PERSONAL_AGENT_BOOTSTRAP_ROOT", prefix, 1);

    const char *current_path = getenv("PATH");
    char path_buf[PATH_MAX * 2];
    snprintf(
        path_buf,
        sizeof(path_buf),
        "%s/usr/local/bin:%s/usr/bin:%s/bin:%s/usr/sbin:%s/sbin%s%s",
        prefix, prefix, prefix, prefix, prefix,
        (current_path && current_path[0]) ? ":" : "",
        (current_path && current_path[0]) ? current_path : ""
    );
    setenv("PATH", path_buf, 1);

    char candidate[PATH_MAX];
    if (!getenv("SSL_CERT_FILE")) {
        const char *certs[] = {"/etc/ssl/cert.pem", "/etc/ssl/certs/ca-certificates.crt"};
        for (size_t i = 0; i < 2; i++) {
            if (join_path(candidate, prefix, certs[i]) && access(candidate, R_OK) == 0) {
                setenv("SSL_CERT_FILE", candidate, 1);
                break;
            }
        }
    }

    if (!getenv("TMPDIR") && join_path(candidate, prefix, "/tmp") && access(candidate, W_OK) == 0) {
        setenv("TMPDIR", candidate, 1);
    }
}

int main(int argc, char **argv) {
    if (geteuid() == 0) {
        fprintf(stderr, "%s-launcher: refusing to run as root (Spec 6.2 requires mobile/UID 501)\n", PA_PROGRAM);
        return 1;
    }

    const char *prefix = resolve_bootstrap_prefix(argc > 0 ? argv[0] : NULL);
    if (!prefix) {
        fprintf(stderr, "%s-launcher: unable to resolve jailbreak bootstrap prefix\n", PA_PROGRAM);
        return 127;
    }

    configure_environment(prefix);

    char executable[PATH_MAX];
    if (!join_path(executable, prefix, "/usr/libexec/personal-agent/" PA_PROGRAM)) {
        fprintf(stderr, "%s-launcher: executable path exceeds PATH_MAX\n", PA_PROGRAM);
        return 127;
    }

    char **args = calloc((size_t)argc + 1, sizeof(char *));
    if (!args) {
        return 126;
    }
    args[0] = executable;
    for (int i = 1; i < argc; i++) {
        args[i] = argv[i];
    }

    execv(executable, args);
    int err = errno;
    free(args);
    fprintf(stderr, "%s-launcher: execv(%s) failed: %s\n", PA_PROGRAM, executable, strerror(err));
    return err == ENOENT ? 127 : 126;
}
