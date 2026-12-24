import Darwin
import Foundation
import VibeBarLocalKit

signal(SIGPIPE, SIG_IGN)
guard CommandLine.arguments.dropFirst().first == "--cursor-hook",
      let account = getpwuid(getuid()) else { exit(0) }
exit(GrokDesktopHook.run(home: String(cString: account.pointee.pw_dir)))
