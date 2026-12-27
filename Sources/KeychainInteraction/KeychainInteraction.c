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

static OSStatus keychainChanged(SecKeychainEvent event, SecKeychainCallbackInfo *info, void *context) {
    KeychainObserver observer = context;
    observer(event == kSecUnlockEvent, event == kSecDeleteEvent);
    return errSecSuccess;
}

bool observeKeychainEvents(KeychainObserver callback) {
    return SecKeychainAddCallback(keychainChanged,
        kSecLockEventMask | kSecUnlockEventMask | kSecDeleteEventMask, callback) == errSecSuccess;
}

OSStatus signingKeychainStatus(SecKeyRef key, bool *unlocked) {
    SecKeychainRef keychain;
    OSStatus result = SecKeychainItemCopyKeychain((SecKeychainItemRef)key, &keychain);
    if (result != errSecSuccess) return result;
    SecKeychainStatus status;
    result = SecKeychainGetStatus(keychain, &status);
    CFRelease(keychain);
    if (result == errSecSuccess) *unlocked = (status & kSecUnlockStateStatus) != 0;
    return result;
}

bool promptToUnlockKeychain(void) {
    return SecKeychainUnlock(NULL, 0, NULL, false) == errSecSuccess;
}
#pragma clang diagnostic pop
