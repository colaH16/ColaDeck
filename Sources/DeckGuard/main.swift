import DeckGuardShared
import Foundation

// Without root or a Developer ID signature there is nothing safe to offer.
guard geteuid() == 0,
      let requirement = try? PeerRequirement.forPeer(DeckGuard.appID, ownID: DeckGuard.helperID)
else { exit(EX_CONFIG) }

let delegate = GuardListenerDelegate() // the listener does not retain it
let listener = NSXPCListener(machServiceName: DeckGuard.helperID)
listener.setConnectionCodeSigningRequirement(requirement)
listener.delegate = delegate

GuardDaemon.shared.start()
listener.resume()
// Not dispatchMain(): the main actor has to stay on the main thread.
CFRunLoopRun()
