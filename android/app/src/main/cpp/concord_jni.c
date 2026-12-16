/*
 * JNI shim between the Kotlin VpnService and libconcord.so's C ABI.
 *
 * Compiled only when libconcord.so is present in
 * android/app/src/main/jniLibs/arm64-v8a/ (the GitHub Actions pipeline
 * builds the core and places it there before the Flutter build; see
 * .github/workflows/build.yml). Without the core the app runs in demo
 * (mock) mode and never loads this library.
 *
 * Concord C ABI used here (concord bins/android/src/abi.rs,
 * crates/ffi/src/abi.rs):
 *   int  concord_start(on_thread_start, context)
 *   int  concord_set_platform_host(const ConcordPlatformHost*)
 *   u64  concord_adopt_fd(int fd)   // core takes ownership, closes fd
 * Dart side additionally uses concord_init_dart_api / concord_open /
 * concord_send / concord_close via dart:ffi (see lib/core_bridge.dart).
 *
 * The platform-host callbacks forward to ProxyVpnService methods:
 *   boolean protect(int fd)                          (VpnService.protect)
 *   int     resolveUid(int protocol, String, String) (ConnectivityManager)
 *   String  resolvePackage(int uid)                  (PackageManager)
 * They may run on any core thread; core threads are attached to the JVM
 * by on_thread_start.
 */
#include <android/log.h>
#include <jni.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#define TAG "concord_jni"
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, TAG, __VA_ARGS__)

typedef struct {
    void *context;
    bool (*protect)(void *context, int32_t fd);
    int32_t (*resolve_uid)(void *context, int32_t protocol,
                           const char *source, const char *target);
    size_t (*resolve_package)(void *context, int32_t uid,
                              uint8_t *buffer, size_t capacity);
    void (*release)(void *context);
} ConcordPlatformHost;

extern int32_t concord_start(void (*on_thread_start)(void *), void *context);
extern int32_t concord_set_platform_host(const ConcordPlatformHost *host);
extern uint64_t concord_adopt_fd(int32_t fd);

static JavaVM *g_vm = NULL;
static jobject g_service = NULL; /* global ref to ProxyVpnService */
static jmethodID g_protect_method = NULL;
static jmethodID g_resolve_uid_method = NULL;
static jmethodID g_resolve_package_method = NULL;

static JNIEnv *attach_env(void) {
    if (g_vm == NULL) return NULL;
    JNIEnv *env = NULL;
    if ((*g_vm)->GetEnv(g_vm, (void **)&env, JNI_VERSION_1_6) == JNI_OK) return env;
    if ((*g_vm)->AttachCurrentThread(g_vm, &env, NULL) != JNI_OK) return NULL;
    return env;
}

static void on_thread_start(void *context) {
    (void)context;
    /* Attach core runtime threads to the JVM once; they stay attached
     * for the life of the process, matching concord_start's contract. */
    (void)attach_env();
}

static bool host_protect(void *context, int32_t fd) {
    (void)context;
    JNIEnv *env = attach_env();
    if (env == NULL || g_service == NULL || g_protect_method == NULL) return false;
    jboolean ok = (*env)->CallBooleanMethod(env, g_service, g_protect_method, (jint)fd);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        return false;
    }
    return ok == JNI_TRUE;
}

static int32_t host_resolve_uid(void *context, int32_t protocol,
                                const char *source, const char *target) {
    (void)context;
    JNIEnv *env = attach_env();
    if (env == NULL || g_service == NULL || g_resolve_uid_method == NULL) return -1;
    jstring j_source = (*env)->NewStringUTF(env, source != NULL ? source : "");
    jstring j_target = (*env)->NewStringUTF(env, target != NULL ? target : "");
    jint uid = (*env)->CallIntMethod(env, g_service, g_resolve_uid_method,
                                     (jint)protocol, j_source, j_target);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        uid = -1;
    }
    if (j_source != NULL) (*env)->DeleteLocalRef(env, j_source);
    if (j_target != NULL) (*env)->DeleteLocalRef(env, j_target);
    return (int32_t)uid;
}

static size_t host_resolve_package(void *context, int32_t uid,
                                   uint8_t *buffer, size_t capacity) {
    (void)context;
    JNIEnv *env = attach_env();
    if (env == NULL || g_service == NULL || g_resolve_package_method == NULL) return 0;
    jstring j_pkg = (jstring)(*env)->CallObjectMethod(
        env, g_service, g_resolve_package_method, (jint)uid);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        return 0;
    }
    if (j_pkg == NULL) return 0;
    const char *pkg = (*env)->GetStringUTFChars(env, j_pkg, NULL);
    if (pkg == NULL) {
        (*env)->DeleteLocalRef(env, j_pkg);
        return 0;
    }
    size_t len = strlen(pkg);
    /* A length above capacity asks the core for one more call with a
     * bigger buffer; copy only what fits. */
    size_t copy = len < capacity ? len : capacity;
    if (copy > 0) memcpy(buffer, pkg, copy);
    (*env)->ReleaseStringUTFChars(env, j_pkg, pkg);
    (*env)->DeleteLocalRef(env, j_pkg);
    return len;
}

JNIEXPORT jint JNICALL
Java_com_example_proxyapp_ConcordNative_startCore(JNIEnv *env, jobject thiz) {
    (void)thiz;
    (*env)->GetJavaVM(env, &g_vm);
    return concord_start(on_thread_start, NULL);
}

JNIEXPORT jint JNICALL
Java_com_example_proxyapp_ConcordNative_registerPlatformHost(
        JNIEnv *env, jobject thiz, jobject service) {
    (void)thiz;
    (*env)->GetJavaVM(env, &g_vm);
    if (service == NULL) {
        /* Clearing the host: the core releases the previous one. */
        int32_t rc = concord_set_platform_host(NULL);
        if (g_service != NULL) {
            (*env)->DeleteGlobalRef(env, g_service);
            g_service = NULL;
        }
        g_protect_method = NULL;
        g_resolve_uid_method = NULL;
        g_resolve_package_method = NULL;
        return rc;
    }
    if (g_service != NULL) (*env)->DeleteGlobalRef(env, g_service);
    g_service = (*env)->NewGlobalRef(env, service);
    jclass cls = (*env)->GetObjectClass(env, service);
    /* VpnService.protect(int) is public in the Android SDK. */
    g_protect_method = (*env)->GetMethodID(env, cls, "protect", "(I)Z");
    g_resolve_uid_method = (*env)->GetMethodID(
        env, cls, "resolveUid", "(ILjava/lang/String;Ljava/lang/String;)I");
    g_resolve_package_method = (*env)->GetMethodID(
        env, cls, "resolvePackage", "(I)Ljava/lang/String;");
    if (g_protect_method == NULL) {
        LOGW("ProxyVpnService.protect not found");
        (*env)->ExceptionClear(env);
        return -1;
    }
    ConcordPlatformHost host = {
        .context = NULL,
        .protect = host_protect,
        .resolve_uid = host_resolve_uid,
        .resolve_package = host_resolve_package,
        .release = NULL,
    };
    return concord_set_platform_host(&host);
}

JNIEXPORT jlong JNICALL
Java_com_example_proxyapp_ConcordNative_adoptTunFd(JNIEnv *env, jobject thiz, jint fd) {
    (void)env; (void)thiz;
    /* Ownership of fd passes to the core; caller must detach it from the
     * ParcelFileDescriptor first (detachFd()) and must not close it. */
    return (jlong)concord_adopt_fd((int32_t)fd);
}
