//
//  TUIMenu.swift
//  Claude Notch
//
//  A numbered choice dialog scraped off the terminal screen. Claude Code's slash-command
//  confirmations (`/model` and friends) fire NO hook of any kind (verified 2026-07-20 via
//  events.log), so the only way to put those choices on the notch is to read the screen and
//  recognise the menu.
//

import Foundation

struct TUIMenu: Equatable {
    struct Option: Equatable, Identifiable {
        let number: Int
        let label: String
        var id: Int { number }
    }

    var question: String
    var options: [Option]
    var selected: Int          // the number of the ❯-highlighted option

    /// Same dialog, ignoring which row the cursor sits on — arrow keys move ❯ and that must not
    /// re-announce the menu.
    func sameChoice(as other: TUIMenu?) -> Bool {
        guard let other else { return false }
        return question == other.question && options == other.options
    }

    /// Recognise a menu at the bottom of the visible screen. Deliberately STRICT — a numbered list
    /// in Claude's prose must never become buttons — so it demands options numbered 1…n contiguously
    /// with the ❯ cursor on exactly one of them.
    ///
    /// ponytail: calibrated to Claude Code's current dialog (❯ cursor, "N. label" rows, question
    /// line above, ≤3 footer lines below). A TUI redesign breaks detection, not the app — retune here.
    static func parse(_ screen: String) -> TUIMenu? {
        // Only the bottom of the screen: a live dialog is always the last thing drawn.
        let lines = Array(screen.split(separator: "\n", omittingEmptySubsequences: false)
            .map(clean).suffix(20))

        struct Row { let index: Int; let number: Int; let label: String; let selected: Bool }
        var rows: [Row] = []
        for (index, line) in lines.enumerated() {
            guard let (number, label, selected) = optionRow(line) else { continue }
            rows.append(Row(index: index, number: number, label: label, selected: selected))
        }
        guard let last = rows.last else { return nil }

        // The trailing CONTIGUOUS block of option rows — a gap means separate lists, not a menu.
        var block: [Row] = [last]
        for row in rows.dropLast().reversed() {
            guard row.index == block[0].index - 1 else { break }
            block.insert(row, at: 0)
        }

        guard lines.count - 1 - last.index <= 3,                       // pinned to the bottom
              (2...9).contains(block.count),                           // answered by one digit key
              block[0].number == 1,
              block.enumerated().allSatisfy({ $0.element.number == $0.offset + 1 }),
              block.filter(\.selected).count == 1                      // the cursor, exactly once
        else { return nil }

        // The question: the nearest non-empty line above the options.
        var question = ""
        var i = block[0].index - 1
        while i >= 0 {
            if !lines[i].isEmpty { question = lines[i]; break }
            i -= 1
        }

        return TUIMenu(question: question.isEmpty ? "Claude is asking" : question,
                       options: block.map { Option(number: $0.number, label: $0.label) },
                       selected: block.first(where: \.selected)!.number)
    }

    /// "❯ 1. Yes" / "  2. No" → (number, label, cursor?). Anything else → nil.
    private static func optionRow(_ line: String) -> (Int, String, Bool)? {
        var s = Substring(line)
        var selected = false
        if s.first == "❯" || s.first == "›" {
            selected = true
            s = s.dropFirst().drop(while: { $0 == " " })
        }
        let digits = s.prefix(while: \.isNumber)
        guard (1...2).contains(digits.count), let number = Int(digits) else { return nil }
        s = s.dropFirst(digits.count)
        guard s.first == "." else { return nil }
        let label = s.dropFirst().drop(while: { $0 == " " })
        guard !label.isEmpty else { return nil }
        return (number, String(label), selected)
    }

    /// Strip the dialog's box-drawing frame and outer whitespace so rows parse the same whether the
    /// menu is bordered or bare.
    private static let frame = CharacterSet(charactersIn: "│┃║╭╮╰╯─═┌┐└┘├┤")
    private static func clean(_ line: Substring) -> String {
        String(String.UnicodeScalarView(line.unicodeScalars.filter { !frame.contains($0) }))
            .trimmingCharacters(in: .whitespaces)
    }
}
