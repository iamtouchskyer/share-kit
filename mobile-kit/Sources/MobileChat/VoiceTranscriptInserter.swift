import MobileCore

/// The shared transcript rule lives in MobileCore so the voice core and both
/// chat hosts can use it without a dependency cycle.
public typealias VoiceTranscriptInserter = MobileCore.VoiceTranscriptInserter
