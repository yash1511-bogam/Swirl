import Foundation

/// The completions of `swirl` for bash, zsh and fish: commands, their actions and options. Transfers aren't completed, since
/// that would ask the server at every Tab.
public enum Completions {
  static let options = ["--json", "--server", "--user", "--socket", "--config", "--help"]
  static let commandOptions: [String: [String]] = [
    "list": ["--filter", "--category", "--label", "--sort"], "add": ["--folder", "--paused", "--category", "--label", "--sequential"],
    "remove": ["--delete-files"], "speed": ["--down", "--up", "--alternative"], "feeds": ["--filter"], "categories": ["--folder"],
    "pair": ["--rights", "--code", "--address"], "hash-password": ["--cost", "--stdin"],
    "backup": ["--encrypt", "--stdin", "--only", "--map", "--fallback", "--replace", "--check"],
    "import": ["--client", "--map", "--fallback", "--keep-states", "--check", "--dry-run"], "proxy-password": ["--clear", "--stdin"],
    "connections": [
      "--name", "--key-id", "--account-id", "--account-name", "--region", "--bucket", "--container", "--host", "--port", "--security", "--username",
      "--share", "--folder", "--domain", "--private-key", "--password", "--secret", "--trust", "--stdin",
    ],
  ]
  static let actions: [String: [String]] = [
    "categories": ["list", "add", "assign"], "feeds": ["list", "add", "remove", "refresh"], "settings": ["get", "set"],
    "devices": ["list", "remove", "rights", "rename"], "servers": ["forget"], "completions": ["bash", "zsh", "fish"], "help": Invocation.commands,
    "backup": ["list", "create", "restore"], "connections": ["list", "add", "change", "test", "remove"],
  ]

  public static func script(for shell: String) -> String {
    switch shell {
    case "zsh": zsh
    case "fish": fish
    default: bash
    }
  }

  static var bash: String {
    let actionCases = actions.sorted { $0.key < $1.key }.map { "    \($0.key)) words=\"\($0.value.joined(separator: " "))\" ;;" }.joined(separator: "\n")
    let optionCases = commandOptions.sorted { $0.key < $1.key }.map { "    \($0.key)) options=\"\($0.value.joined(separator: " "))\" ;;" }.joined(separator: "\n")
    return """
      # bash completion for swirl
      _swirl() {
        local current="${COMP_WORDS[COMP_CWORD]}" command="" words="" options="\(options.joined(separator: " "))"
        local index
        for ((index = 1; index < COMP_CWORD; index++)); do
          case "${COMP_WORDS[index]}" in
            --server|--user|--socket|--config) index=$((index + 1)) ;;
            -*) ;;
            *) command="${COMP_WORDS[index]}"; break ;;
          esac
        done
        if [[ -z "$command" ]]; then
          COMPREPLY=($(compgen -W "\(Invocation.commands.joined(separator: " ")) $options" -- "$current"))
          return
        fi
        case "$command" in
      \(actionCases)
        esac
        case "$command" in
      \(optionCases)
        esac
        case "${COMP_WORDS[COMP_CWORD-1]}" in
          --filter) words="all downloading seeding paused active error complete queued checking"; options="" ;;
          --sort) words="queue name added progress size down up ratio"; options="" ;;
          --rights) words="look add control manage"; options="" ;;
          --alternative) words="on off"; options="" ;;
          --check) words="quick full"; options="" ;;
          --client) words="qbittorrent transmission deluge utorrent"; options="" ;;
          --only) words="transfers settings feeds connections"; options="" ;;
          --folder|--fallback|--socket|--config) COMPREPLY=($(compgen -d -- "$current")); return ;;
        esac
        if [[ "$command" == "add" && "$current" != -* ]]; then
          COMPREPLY=($(compgen -f -X '!*.torrent' -- "$current") $(compgen -d -- "$current"))
          return
        fi
        COMPREPLY=($(compgen -W "$words $options" -- "$current"))
      }
      complete -F _swirl swirl

      """
  }

  static var zsh: String {
    let commands = Invocation.commands.map { "'\($0)'" }.joined(separator: " ")
    let actionCases = actions.sorted { $0.key < $1.key }.map { "      (\($0.key)) _values 'action' \($0.value.map { "'\($0)'" }.joined(separator: " ")) ;;" }.joined(separator: "\n")
    return """
      #compdef swirl
      # zsh completion for swirl
      _swirl() {
        local -a options
        options=(\(options.map { "'\($0)'" }.joined(separator: " ")) \(Set(commandOptions.values.flatMap { $0 }).sorted().map { "'\($0)'" }.joined(separator: " ")))
        if (( CURRENT == 2 )); then
          _values 'command' \(commands)
          return
        fi
        if [[ "$words[CURRENT]" == -* ]]; then
          _values 'option' $options
          return
        fi
        case "$words[2]" in
          (add) _files -g '*.torrent' ;;
      \(actionCases)
        esac
      }
      _swirl "$@"

      """
  }

  static var fish: String {
    var lines = ["# fish completion for swirl", "complete -c swirl -f"]
    for command in Invocation.commands { lines.append("complete -c swirl -n '__fish_use_subcommand' -a '\(command)'") }
    for (command, words) in actions.sorted(by: { $0.key < $1.key }) {
      lines.append("complete -c swirl -n '__fish_seen_subcommand_from \(command)' -a '\(words.joined(separator: " "))'")
    }
    for (command, options) in commandOptions.sorted(by: { $0.key < $1.key }) {
      for option in options { lines.append("complete -c swirl -n '__fish_seen_subcommand_from \(command)' -l '\(option.dropFirst(2))'") }
    }
    for option in options { lines.append("complete -c swirl -l '\(option.dropFirst(2))'") }
    lines.append("complete -c swirl -n '__fish_seen_subcommand_from add' -F")
    return lines.joined(separator: "\n") + "\n"
  }
}
