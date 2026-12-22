import Foundation

/// Automatic shell completion script generation (`zsh`, `bash`, `fish`) from an app's declared commands.
extension AgentApp {
    /// Generates a shell completion script for `zsh`, `bash`, or `fish`.
    public func completions(for shell: String) throws -> String {
        switch shell.lowercased() {
        case "zsh": return zshCompletions()
        case "bash": return bashCompletions()
        case "fish": return fishCompletions()
        default: throw AgentError.usage("unsupported shell \"\(shell)\". Use zsh, bash, or fish")
        }
    }

    private var safeIdentifier: String {
        String(command.map { ($0.isASCII && ($0.isLetter || $0.isNumber)) ? $0 : "_" })
    }

    private func topLevelEntries() -> [(word: String, summary: String)] {
        var seen = Set<String>()
        var result: [(String, String)] = []
        for cmd in commands {
            guard let first = cmd.words.first, !seen.contains(first) else { continue }
            seen.insert(first)
            let summary = cmd.words.count == 1 ? cmd.summary : "\(first) commands"
            result.append((first, summary))
        }
        for verb in verbs where !seen.contains(verb.name) {
            seen.insert(verb.name)
            result.append((verb.name, verb.summary))
        }
        for builtin in [("help", "Show help"), ("version", "Show version"), ("mcp", "Run MCP server"), ("completions", "Generate shell completions")] {
            if !seen.contains(builtin.0) {
                seen.insert(builtin.0)
                result.append(builtin)
            }
        }
        return result
    }

    private func subcommandsByFirstWord() -> [(first: String, children: [(word: String, summary: String)])] {
        var order: [String] = []
        var map: [String: [(String, String)]] = [:]
        for cmd in commands where cmd.words.count >= 2 {
            let first = cmd.words[0]
            let second = cmd.words[1]
            if map[first] == nil { order.append(first); map[first] = [] }
            if map[first]?.contains(where: { $0.0 == second }) != true {
                map[first]?.append((second, cmd.summary))
            }
        }
        return order.map { ($0, map[$0] ?? []) }
    }

    private func optionSpecs(for command: AgentCommand<Model>) -> [(flag: String, help: String, takesValue: Bool)] {
        var specs = command.params.filter { !$0.positional }.map { param in
            ("--\(param.name)", param.help, param.kind != .boolean)
        }
        if command.destructive {
            specs.append(("--yes", "Confirm destructive action", false))
        }
        specs.append(("--json", "Output JSON", false))
        specs.append(("--no-launch", "Do not launch the app", false))
        specs.append(("--help", "Show command help", false))
        return specs
    }

    private static func escapeSingleQuote(_ text: String) -> String {
        text.replacingOccurrences(of: "'", with: "'\\''")
    }

    private static func escapeZshDesc(_ text: String) -> String {
        escapeSingleQuote(text.replacingOccurrences(of: ":", with: "\\:").replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]"))
    }

    private func zshCompletions() -> String {
        let fn = "_\(safeIdentifier)"
        var lines: [String] = [
            "#compdef \(command)",
            "",
            "\(fn)() {",
            "  local -a top_commands",
            "  top_commands=(",
        ]
        for entry in topLevelEntries() {
            lines.append("    '\(entry.word):\(Self.escapeZshDesc(entry.summary))'")
        }
        lines += [
            "  )",
            "",
            "  if (( CURRENT == 2 )); then",
            "    _describe -t commands '\(command) command' top_commands",
            "    return",
            "  fi",
            "",
            "  case \"$words[2]\" in",
            "    completions)",
            "      if (( CURRENT == 3 )); then",
            "        _values 'shell' zsh bash fish",
            "      fi",
            "      return",
            "      ;;",
        ]
        let groups = subcommandsByFirstWord()
        let multiWordFirsts = Set(groups.map(\.first))
        for group in groups {
            lines.append("    \(group.first))")
            lines.append("      if (( CURRENT == 3 )); then")
            lines.append("        local -a subcommands")
            lines.append("        subcommands=(")
            for child in group.children {
                lines.append("          '\(child.word):\(Self.escapeZshDesc(child.summary))'")
            }
            lines.append("        )")
            lines.append("        _describe -t subcommands '\(group.first) subcommand' subcommands")
            lines.append("        return")
            lines.append("      fi")
            lines.append("      case \"$words[3]\" in")
            for cmd in commands where cmd.words.count >= 2 && cmd.words[0] == group.first {
                let opts = optionSpecs(for: cmd).map { spec in
                    let desc = Self.escapeZshDesc(spec.help)
                    return spec.takesValue ? "'\(spec.flag)[\(desc)]:value:'" : "'\(spec.flag)[\(desc)]'"
                }.joined(separator: " ")
                lines.append("        \(cmd.words[1])) _arguments \(opts) ;;")
            }
            lines.append("      esac")
            lines.append("      ;;")
        }
        for cmd in commands where cmd.words.count == 1 && !multiWordFirsts.contains(cmd.words[0]) {
            let opts = optionSpecs(for: cmd).map { spec in
                let desc = Self.escapeZshDesc(spec.help)
                return spec.takesValue ? "'\(spec.flag)[\(desc)]:value:'" : "'\(spec.flag)[\(desc)]'"
            }.joined(separator: " ")
            lines.append("    \(cmd.words[0])) _arguments \(opts) ;;")
        }
        lines += [
            "  esac",
            "}",
            "",
            "compdef \(fn) \(command)",
        ]
        return lines.joined(separator: "\n")
    }

    private func bashCompletions() -> String {
        let fn = "_\(safeIdentifier)_completions"
        let topWords = topLevelEntries().map(\.word).joined(separator: " ")
        var lines: [String] = [
            "\(fn)() {",
            "  local cur=\"${COMP_WORDS[COMP_CWORD]}\"",
            "  local cmd=\"${COMP_WORDS[1]}\"",
            "  local sub=\"${COMP_WORDS[2]}\"",
            "  if [[ $COMP_CWORD -eq 1 ]]; then",
            "    COMPREPLY=( $(compgen -W \"\(topWords)\" -- \"$cur\") )",
            "    return",
            "  fi",
            "  case \"$cmd\" in",
            "    completions)",
            "      if [[ $COMP_CWORD -eq 2 ]]; then",
            "        COMPREPLY=( $(compgen -W \"zsh bash fish\" -- \"$cur\") )",
            "      fi",
            "      ;;",
        ]
        let groups = subcommandsByFirstWord()
        let multiWordFirsts = Set(groups.map(\.first))
        for group in groups {
            let subWords = group.children.map(\.word).joined(separator: " ")
            lines.append("    \(group.first))")
            lines.append("      if [[ $COMP_CWORD -eq 2 ]]; then")
            lines.append("        COMPREPLY=( $(compgen -W \"\(subWords)\" -- \"$cur\") )")
            lines.append("      else")
            lines.append("        case \"$sub\" in")
            for cmd in commands where cmd.words.count >= 2 && cmd.words[0] == group.first {
                let flags = optionSpecs(for: cmd).map(\.flag).joined(separator: " ")
                lines.append("          \(cmd.words[1])) COMPREPLY=( $(compgen -W \"\(flags)\" -- \"$cur\") ) ;;")
            }
            lines.append("        esac")
            lines.append("      fi")
            lines.append("      ;;")
        }
        for cmd in commands where cmd.words.count == 1 && !multiWordFirsts.contains(cmd.words[0]) {
            let flags = optionSpecs(for: cmd).map(\.flag).joined(separator: " ")
            lines.append("    \(cmd.words[0])) COMPREPLY=( $(compgen -W \"\(flags)\" -- \"$cur\") ) ;;")
        }
        lines += [
            "  esac",
            "}",
            "complete -F \(fn) \(command)",
        ]
        return lines.joined(separator: "\n")
    }

    private func fishCompletions() -> String {
        var lines: [String] = ["# Fish completions for \(command)"]
        for entry in topLevelEntries() {
            lines.append("complete -c \(command) -f -n '__fish_use_subcommand' -a '\(entry.word)' -d '\(Self.escapeSingleQuote(entry.summary))'")
        }
        lines.append("complete -c \(command) -f -n '__fish_seen_subcommand_from completions' -a 'zsh bash fish'")
        let groups = subcommandsByFirstWord()
        let multiWordFirsts = Set(groups.map(\.first))
        for group in groups {
            let subList = group.children.map(\.word).joined(separator: " ")
            for child in group.children {
                lines.append("complete -c \(command) -f -n '__fish_seen_subcommand_from \(group.first); and not __fish_seen_subcommand_from \(subList)' -a '\(child.word)' -d '\(Self.escapeSingleQuote(child.summary))'")
            }
            for cmd in commands where cmd.words.count >= 2 && cmd.words[0] == group.first {
                for spec in optionSpecs(for: cmd) {
                    let longName = String(spec.flag.dropFirst(2))
                    let req = spec.takesValue ? " -r" : ""
                    lines.append("complete -c \(command) -f -n '__fish_seen_subcommand_from \(group.first); and __fish_seen_subcommand_from \(cmd.words[1])' -l '\(longName)'\(req) -d '\(Self.escapeSingleQuote(spec.help))'")
                }
            }
        }
        for cmd in commands where cmd.words.count == 1 && !multiWordFirsts.contains(cmd.words[0]) {
            for spec in optionSpecs(for: cmd) {
                let longName = String(spec.flag.dropFirst(2))
                let req = spec.takesValue ? " -r" : ""
                lines.append("complete -c \(command) -f -n '__fish_seen_subcommand_from \(cmd.words[0])' -l '\(longName)'\(req) -d '\(Self.escapeSingleQuote(spec.help))'")
            }
        }
        return lines.joined(separator: "\n")
    }
}
