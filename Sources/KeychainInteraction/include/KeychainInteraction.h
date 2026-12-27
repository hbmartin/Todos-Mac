#include <stdbool.h>
#include <Security/Security.h>

bool disableKeychainPrompts(void);
bool defaultKeychainUnlocked(void);
OSStatus signingKeychainStatus(SecKeyRef _Nonnull key, bool * _Nonnull unlocked);
typedef void (*KeychainObserver)(bool unlocked, bool deleted);
bool observeKeychainEvents(KeychainObserver _Nonnull callback);
bool promptToUnlockKeychain(void);
