// Skydive Remote: the recovery helper's entry point for the Xcode build
// (embedded as Contents/MacOS/SkydiveRecoveryAgent). The SwiftPM build of
// the same agent is SkydiveKit/Sources/skydive-recovery-agent/main.swift.
import SkydiveMac

MainActor.assumeIsolated { RecoveryAgentMain.run() }
