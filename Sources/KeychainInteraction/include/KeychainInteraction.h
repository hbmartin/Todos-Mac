#include <stdbool.h>
#include <Security/Security.h>

bool disableKeychainPrompts(void);
bool defaultKeychainUnlocked(void);
OSStatus signingKeychainStatus(SecKeyRef _Nonnull key, bool * _Nonnull unlocked);
typedef void (*KeychainObserver)(SecKeychainEvent event);
bool observeKeychainEvents(KeychainObserver _Nonnull callback);
bool promptToUnlockKeychain(void);
