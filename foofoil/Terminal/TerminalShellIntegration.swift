import Foundation

nonisolated enum TerminalShellIntegration {
    static let osc = 777
    static let maximumCommandBytes = 8_192

    /// 将命令文本编码在 OSC 内，不让引号、分号或多行文本进入终端的控制序列。
    static func script(shell: String, token: String) -> String {
        let common = #"""
        __foofoil_emit() {
            builtin printf '\033]777;foofoil-history-\#(token);%s\007' "$1"
        }
        __foofoil_record() {
            local LC_ALL=C
            (( ${#1} <= \#(maximumCommandBytes) )) || return 0
            local encoded
            encoded=$(builtin printf '%s' "$1" | /usr/bin/base64) || return 0
            __foofoil_emit "command;${encoded//$'\n'/}"
        }
        """#
        let hooks: String
        if shell == "zsh" {
            hooks = #"""
            __foofoil_prompt() { __foofoil_submitted=''; __foofoil_emit prompt; }
            __foofoil_finish() { __foofoil_submitted=$BUFFER; __foofoil_emit submit; }
            __foofoil_preexec() {
                local submitted="${1:-${__foofoil_submitted-}}"
                __foofoil_submitted=''
                __foofoil_emit busy
                [[ -z "$submitted" ]] || __foofoil_record "$submitted"
            }
            autoload -Uz add-zsh-hook add-zle-hook-widget
            add-zsh-hook preexec __foofoil_preexec
            add-zle-hook-widget line-init __foofoil_prompt
            add-zle-hook-widget line-finish __foofoil_finish
            """#
        } else {
            // macOS 自带 Bash 3.2 没有 PS0；已有 DEBUG trap 时保留用户的集成。
            hooks = #"""
            if [[ -z "$(trap -p DEBUG)" ]] && [[ -o emacs || -o vi ]]; then
                __foofoil_prompt() {
                    local result=$?
                    # 以每次提示符出现时的历史为基准，避免重用上一次执行期间修改的条目。
                    __foofoil_previous_history=$(HISTTIMEFORMAT= builtin history 1)
                    __foofoil_armed=1
                    __foofoil_emit prompt
                    return "$result"
                }
                __foofoil_preexec() {
                    [[ ${__foofoil_armed-} == 1 ]] || return 0
                    __foofoil_armed=0
                    __foofoil_emit busy
                    local entry trimmed command
                    entry=$(HISTTIMEFORMAT= builtin history 1)
                    if [[ "$entry" != "$__foofoil_previous_history" ]]; then
                        trimmed=${entry#"${entry%%[![:blank:]]*}"}
                        command=${trimmed#*[\ *]}
                        [[ "$command" == ' '* ]] && __foofoil_record "${command# }"
                    fi
                    return 0
                }
                if (( BASH_VERSINFO[0] >= 5 )) && [[ "$(declare -p PROMPT_COMMAND 2>/dev/null)" == 'declare -a '* ]]; then
                    PROMPT_COMMAND+=(__foofoil_prompt)
                else
                    PROMPT_COMMAND="${PROMPT_COMMAND:+${PROMPT_COMMAND}$'\n'}__foofoil_prompt"
                fi
                trap '__foofoil_preexec' DEBUG
            fi
            """#
        }
        return "\n" + common + "\n" + hooks + "\n"
    }
}
