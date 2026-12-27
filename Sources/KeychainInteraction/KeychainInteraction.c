#include "KeychainInteraction.h"
#include <Security/Security.h>

// kSecUseAuthenticationContext doesn't suppress prompts for login-keychain
// keys. This setting applies to the entire calling process.
bool disableKeychainPrompts(void) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return SecKeychainSetUserInteractionAllowed(false) == errSecSuccess;
}

bool defaultKeychainUnlocked(void) {
    SecKeychainStatus status;
    return SecKeychainGetStatus(NULL, &status) == errSecSuccess &&
        (status & kSecUnlockStateStatus) != 0;
}

bool signingKeychainUnlocked(SecKeyRef key) {
    SecKeychainRef keychain;
    if (SecKeychainItemCopyKeychain((SecKeychainItemRef)key, &keychain) != errSecSuccess) {
        return false;
    }
    SecKeychainStatus status;
    OSStatus result = SecKeychainGetStatus(keychain, &status);
    CFRelease(keychain);
    return result == errSecSuccess && (status & kSecUnlockStateStatus) != 0;
}

bool promptToUnlockKeychain(void) {
    return SecKeychainUnlock(NULL, 0, NULL, false) == errSecSuccess;
}
#pragma clang diagnostic pop
