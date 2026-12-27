#include <stdbool.h>
#include <Security/Security.h>

bool disableKeychainPrompts(void);
bool defaultKeychainUnlocked(void);
bool signingKeychainUnlocked(SecKeyRef _Nonnull key);
bool promptToUnlockKeychain(void);
