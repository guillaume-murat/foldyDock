import Foundation
import Combine

public protocol NowPlayingServiceProviding: AnyObject {
    var statePublisher: AnyPublisher<NowPlayingState, Never> { get }
    var currentState: NowPlayingState { get }
    func setActive(_ active: Bool)
    func playPause()
    func nextTrack()
    func previousTrack()
    func activateSource()
}

public extension NowPlayingServiceProviding {
    func setActive(_ active: Bool) {}
}
