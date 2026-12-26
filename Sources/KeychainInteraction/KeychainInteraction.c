#include "KeychainInteraction.h"
#include <Security/Security.h>

// kSecUseAuthenticationContext doesn't suppress prompts for login-keychain
// keys. This setting applies to the entire calling process.
bool disableKeychainPrompts(void) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return SecKeychainSetUserInteractionAllowed(false) == errSecSuccess;
#pragma clang diagnostic pop
}
