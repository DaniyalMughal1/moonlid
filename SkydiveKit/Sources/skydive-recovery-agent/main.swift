// skydive-recovery-agent: the independent recovery agent (see SkydiveMac/RecoveryAgent.swift).
//
//   skydive-recovery-agent            run until stopped (what launchd runs)
//   skydive-recovery-agent --once     one check, then exit
//   options: --dir PATH (watch another folder, for testing)  --verbose
import SkydiveMac

MainActor.assumeIsolated { RecoveryAgentMain.run() }
