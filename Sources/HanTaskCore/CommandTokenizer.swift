import Foundation

public enum CommandTokenizer {
    public static func tokenize(_ input: String) throws -> [String] {
        var tokens: [String] = []
        var current = ""
        var inSingleQuote = false
        var inDoubleQuote = false
        var isEscaping = false
        var tokenStarted = false

        for ch in input {
            if isEscaping {
                current.append(ch)
                isEscaping = false
                tokenStarted = true
                continue
            }

            if ch == "\\" && !inSingleQuote {
                isEscaping = true
                tokenStarted = true
                continue
            }

            if ch == "'" && !inDoubleQuote {
                inSingleQuote.toggle()
                tokenStarted = true
                continue
            }

            if ch == "\"" && !inSingleQuote {
                inDoubleQuote.toggle()
                tokenStarted = true
                continue
            }

            if ch.isWhitespace && !inSingleQuote && !inDoubleQuote {
                if tokenStarted {
                    tokens.append(current)
                    current = ""
                    tokenStarted = false
                }
                continue
            }

            current.append(ch)
            tokenStarted = true
        }

        if isEscaping {
            throw HanTaskError.ipcError("명령 문자열 끝의 이스케이프(\\)가 완료되지 않았습니다.")
        }
        if inSingleQuote || inDoubleQuote {
            throw HanTaskError.ipcError("명령 문자열의 따옴표가 닫히지 않았습니다.")
        }
        if tokenStarted {
            tokens.append(current)
        }
        return tokens
    }
}
