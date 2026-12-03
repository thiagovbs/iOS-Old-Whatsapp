#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>

// Go has already evaluated trust when it asks for the verified chain.
// Resolve its newer Security.framework import inside this executable.
CFArrayRef CopyLegacyTrustChain(SecTrustRef trust)
    __asm__("_SecTrustCopyCertificateChain");

CFArrayRef CopyLegacyTrustChain(SecTrustRef trust) {
    if (trust == NULL) {
        return NULL;
    }

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CFIndex count = SecTrustGetCertificateCount(trust);
    if (count <= 0) {
        return NULL;
    }

    CFMutableArrayRef chain = CFArrayCreateMutable(NULL, count, &kCFTypeArrayCallBacks);
    if (chain == NULL) {
        return NULL;
    }

    for (CFIndex index = 0; index < count; index++) {
        SecCertificateRef certificate = SecTrustGetCertificateAtIndex(trust, index);
        if (certificate == NULL) {
            CFRelease(chain);
            return NULL;
        }
        CFArrayAppendValue(chain, certificate);
    }
#pragma clang diagnostic pop

    return chain;
}
