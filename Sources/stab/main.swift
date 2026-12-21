import Foundation
import StabCore

// Command-line front end. Subcommands are wired up as milestones land (see plan.md §4).
let usage = """
usage: stab probe <file>
       stab analyze <file>
"""

let args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else {
    print(usage)
    exit(64)
}
print("stab: '\(command)' is not available yet.\n\(usage)")
exit(64)
