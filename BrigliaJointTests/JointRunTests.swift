import BrigliaLink
import UIKit
import XCTest
@testable import Briglia

/// The iPhone's half of a joint run: this app, with its own store, link and storage, against a real computer. The
/// script that starts the computer hands over the folder with its pairing code. Without it every test is skipped.
/// The buttons are pressed through the models behind the screens; every reason is what a person would see.
@MainActor
final class JointRunTests: XCTestCase {
    private struct Stop: Error { let text: String }

    /// The system's question, answered when the run says so. The real one is in the lab scene `delete`.
    private final class Question: AssistantOwnerCheck {
        private var answer: (@MainActor @Sendable (Bool) -> Void)?
        func evaluate(deleting name: String, _ completion: @escaping @MainActor @Sendable (Bool) -> Void) { answer = completion }
        func agree() { answer?(true) }
        func cancel() { answer = nil }
    }

    private nonisolated static let exchange = ProcessInfo.processInfo.environment["JOINT_EXCHANGE"].map { URL(fileURLWithPath: $0) }
    private nonisolated static let answer = ProcessInfo.processInfo.environment["JOINT_ANSWER"] ?? ""

    /// The very store the app's screens use.
    private var store: AppStore { BrigliaApp.installation.1 }
    /// The main assistant of each computer, by its name.
    private var mains: [String: AssistantPanel.Row.ID] = [:]
    /// The main assistant of the computer that the steps are about. With two computers `place` is its part of the list.
    private var main = "First"
    private var place: AssistantPanel.Section.ID?
    private let owner = Question()

    override func setUpWithError() throws {
        if Self.exchange == nil { throw XCTSkip("Only in a joint run with a computer.") }
    }

    // MARK: what a person does

    func testPair() async {
        await joint {
            try await self.scan()
            try await self.list(["First bree"])
        }
    }

    func testCreate() async {
        await joint {
            try await self.scan()
            try await self.list(["First bree"])
            try await self.create("Work", .ginger)
            try await self.list(["First bree", "Work ginger"])
        }
    }

    /// First is at work. The tap on Create reaches the computer, and its answer is lost with the connection. When the
    /// connection is back there is one Work, and First goes on with what it was doing.
    func testCreateLosesTheReply() async {
        await joint {
            try await self.scan()
            try await self.list(["First bree"])
            try await self.keepBusy("First")
            try await self.create("Work", .ginger, losesTheReply: true)
            try await self.list(["First bree", "Work ginger"])
            try await self.open("Work")
            try await self.list(["First bree", "Work ginger"])
            try await self.open("First")
            try await self.finish("First", answers: 1)
        }
    }

    func testCreateAndChat() async {
        await joint {
            try await self.pairAndCreateWork()
            let question = "What is on today?"
            try await self.ask(question, answers: 1)
            try await self.open("First")
            XCTAssertFalse(self.store.messages.contains { $0.text == question || $0.text == Self.answer }, "First's chat: it shows what was said in Work's")
        }
    }

    func testRename() async {
        await joint {
            try await self.pairAndCreateWork()
            try await self.renameWork()
            try await self.list(["First bree", "Studio ginger"])
        }
    }

    /// First is killed when the computer has just saved Work's new name, before it can answer, and is started again. The
    /// iPhone finds out by itself that the name was changed: nobody presses "Try again". New assistant works afterwards.
    func testRestartDuringRename() async {
        await joint {
            try await self.pairAndCreateWork()
            let page = try await self.settings()
            try await self.please("kill-when-saved", "the script lying in wait for First", 10)
            try await self.wait("Save on Work's settings page", Self.question, { "\(page.state)" }) {
                page.reconcile()
                page.rename("Studio")
                guard let button = page.applyButton else { return false }
                await page.apply(button)
                return page.hasRequest
            }
            try await self.please("killed", "First being killed as soon as the new name was saved", 60)
            try await self.settled("the new name", ["First bree", "Studio ginger"], page)
            try await self.create("Home", .tofu)
            try await self.list(["First bree", "Studio ginger", "Home tofu"])
            try await self.open("First")
            try await self.ask("And now, First?", answers: 1)
        }
    }

    /// The same when the computer has just finished deleting Work.
    func testRestartDuringDelete() async {
        await joint {
            try await self.pairAndCreateWork()
            try await self.please("kill-when-saved", "the script lying in wait for First", 10)
            let page = try await self.confirmDeletion()
            try await self.please("killed", "First being killed as soon as Work was deleted", 90)
            try await self.settled("the deletion", ["First bree"], page)
            try await self.create("Home", .tofu)
            try await self.list(["First bree", "Home tofu"])
            try await self.open("First")
            try await self.ask("And now, First?", answers: 1)
        }
    }

    func testChangeAI() async {
        await joint {
            try await self.pairAndCreateWork()
            var draft: AIChoiceDraft?
            var before: PickerEffort?, wanted: PickerEffort?
            try await self.wait("Apply on Work's AI page", Self.question, { self.ai }) {
                guard let anchor = AIChatAnchor(self.store), let context = AIChoiceContext.chat(anchor, in: self.store) else { return false }
                let page = AIChoiceDraft(context: context)
                page.visible = true
                before = context.active?.effort
                let others = page.model?.efforts.filter { $0 != before } ?? []
                wanted = others.contains(.high) ? .high : others.first
                guard let effort = wanted else { return false }
                page.selectEffort(effort)
                guard let choice = page.candidate(in: self.store) else { return false }
                draft = page
                await page.apply(choice, in: self.store)
                return true
            }
            if let refused = draft?.rejection { throw Stop(text: "Work's AI: the app did not send the choice (\(refused))") }
            try await self.wait("Work showing its new AI setting", Self.question, { self.ai }) {
                guard let entry = AIChoiceEntry(store: self.store) else { return false }
                if entry.status == .failed || entry.status == .stale { throw Stop(text: "Work's AI: the computer refused the choice (\(self.ai))") }
                return entry.context?.active?.effort == wanted
            }
            try await self.open("First")
            try await self.wait("First's AI setting", Self.question, { self.ai }) { AIChoiceEntry(store: self.store)?.context?.active != nil }
            XCTAssertEqual(AIChoiceEntry(store: self.store)?.context?.active?.effort, before, "First's AI: it changed together with Work's")
        }
    }

    /// First and Work are both at work when Work gets another provider, model, effort and host in its own chat. Work takes
    /// them once, when its task ends, also while First's chat is the open one. First keeps its own.
    func testChangeAIWhileWorking() async {
        await joint {
            try await self.pairAndCreateWork()
            try await self.open("First")
            let kept = try await self.shownAI("First")
            try await self.keepBusy("First")
            try await self.open("Work")
            try await self.keepBusy("Work")
            let before = try await self.shownAI("Work")
            try await self.chooseOnOpenRouter(model: "deepseek/deepseek-v4.1-flash-1017", effort: .low, host: .company("deepinfra"))
            try await self.wait("Work's new AI waiting for the end of its task", Self.question, { self.ai }) {
                guard let entry = AIChoiceEntry(store: self.store) else { return false }
                if entry.status == .applied { throw Stop(text: "Work's AI: it changed in the middle of its task (\(self.ai))") }
                return entry.status == .pending && entry.context != nil
            }
            let workGoesOn = try await self.readAgain().working
            XCTAssertEqual(workGoesOn, true, "Work: it stopped working when its AI was chosen")
            let during = try await self.shownAI("Work")
            XCTAssertEqual(during, before, "Work's AI: another one is shown as in use before its task ended")

            try await self.open("First")
            let same = try await self.shownAI("First")
            XCTAssertEqual(same, kept, "First's AI: it changed together with Work's")
            try self.leave("please-answer-Work")
            try await self.wait("Work's answer arriving while First's chat is open", 90, { self.shown }) {
                self.store.assistants.first { $0.name == "Work" }?.preview == Self.answer
            }
            try await self.shows("Work", working: false)
            let firstGoesOn = try await self.readAgain().working
            XCTAssertEqual(firstGoesOn, true, "First: it stopped working when Work finished")

            try await self.open("Work")
            try await self.finish("Work", answers: 1)
            try await self.usesOnOpenRouter(model: "deepseek/deepseek-v4.1-flash-1017", effort: .low, host: .company("deepinfra"))
            try await self.ask("And now, Work?", answers: 2)
            let after = try await self.shownAI("Work")

            try await self.open("First")
            try await self.finish("First", answers: 1)
            try await self.ask("And now, First?", answers: 2)
            let still = try await self.shownAI("First")
            XCTAssertEqual(still, kept, "First's AI: it changed together with Work's")
            // The Mac app's list is compared with this at the end.
            try JSONEncoder().encode(["First": still, "Work": after]).write(to: XCTUnwrap(Self.exchange).appendingPathComponent("shown-ai"))
        }
    }

    /// First and Work use the computer's one OpenRouter key. It is replaced once, in First's settings. Both use the new one
    /// from then on, and each keeps its own spending limit, which the script sets and compares.
    func testReplaceKey() async {
        await joint {
            try await self.pairAndCreateWork()
            try await self.please("limits", "a spending limit of its own for each assistant", 30)
            try await self.open("Work")
            try await self.ask("And now, Work?", answers: 1)
            let shared = try await self.savedKey()
            try await self.open("First")
            try await self.ask("And now, First?", answers: 1)
            let old = try await self.savedKey()
            XCTAssertEqual(old, shared, "The saved key: First and Work don't show the same one")

            try await self.replaceKey(with: "sk-or-v1-SYNTHETIC-joint-second")
            let new = try await self.savedKey()
            XCTAssertEqual(new, "cond", "First: the page shows another key than the new one")
            try await self.ask("And now, First?", answers: 2, times: 2)
            try await self.open("Work")
            let seen = try await self.savedKey()
            XCTAssertEqual(seen, "cond", "Work: the page shows another key than the new one")
            try await self.ask("And now, Work?", answers: 2, times: 2)
        }
    }

    func testDelete() async {
        await joint {
            try await self.pairAndCreateWork()
            try await self.open("First")
            try await self.ask("What is on today, First?", answers: 1)
            try await self.open("Work")
            try await self.ask("What is on today, Work?", answers: 1)
            let work = try XCTUnwrap(self.store.current?.id)
            try await self.delete()
            try await self.list(["First bree"])
            try await self.chatIsGone(work)
            try await self.open("First")
            try await self.ask("And now, First?", answers: 2)
        }
    }

    /// Work can't be stopped at first: nothing is deleted, and Work is on again and goes on in its chat. Then it is deleted
    /// in the middle of a task. First keeps its chat, its AI and the saved key.
    func testDeleteWhileWorking() async {
        await joint {
            try await self.pairAndCreateWork()
            try await self.open("First")
            try await self.ask("What is on today, First?", answers: 1)
            let ai = try await self.shownAI("First"), key = try await self.savedKey()
            try await self.open("Work")
            try await self.ask("What is on today, Work?", answers: 1)

            try await self.please("freeze-Work", "Work hanging, so that it can't be stopped", 20)
            try await self.delete(refused: .stopFailed)
            XCTAssertEqual(self.rows.map(\.name).sorted(), ["First", "Work"], "The list after Work could not be deleted")
            try await self.please("wake-Work", "Work being on again", 90)
            try await self.list(["First bree", "Work ginger"])
            try await self.open("Work")
            try await self.ask("And now, Work?", answers: 2)

            try await self.keepBusy("Work")
            let work = try XCTUnwrap(self.store.current?.id)
            try await self.delete()
            try await self.list(["First bree"])
            try await self.chatIsGone(work)
            try await self.open("First")
            try await self.ask("And now, First?", answers: 2)
            let sameAI = try await self.shownAI("First"), sameKey = try await self.savedKey()
            XCTAssertEqual(sameAI, ai, "First's AI after Work was deleted")
            XCTAssertEqual(sameKey, key, "First's key after Work was deleted")
        }
    }

    /// Briglia is stopped and started again on the computer while the app stays open. Work's chat goes on in the same
    /// place, and the computer still makes a new assistant.
    func testRestart() async {
        await joint {
            try await self.pairAndCreateWork()
            try await self.ask("What is on today?", answers: 1)
            try await self.restartComputer()
            try await self.open("Work")
            try await self.ask("And tomorrow?", answers: 2)
            try await self.list(["First bree", "Work ginger"])
            try await self.create("Home", .tofu, opensChat: true)
            try await self.list(["First bree", "Work ginger", "Home tofu"])
        }
    }

    /// As after a restart of the computer, a restored backup or the move to a new one: Briglia is off, all its files become
    /// other ones with the same content, and Briglia is on again. Nobody scans a code: both chats go on over the same
    /// connection, and everything the iPhone can do with an assistant works.
    func testMovedFiles() async {
        await joint {
            try await self.pairAndCreateWork()
            for name in ["First", "Work"] {
                try await self.open(name)
                try await self.ask("What is on today, \(name)?", answers: 1)
            }
            try await self.list(["First bree", "Work ginger"])
            let before = self.rows.map(\.target), ai = try await self.shownAI("Work")
            try await self.please("move-files", "everything off, all files being other ones, and everything on again", 420)

            try await self.list(["First bree", "Work ginger"])
            for name in ["First", "Work"] {
                try await self.open(name)
                try await self.ask("And now, \(name)?", answers: 2)
                try await self.holds(["What is on today, \(name)?", "And now, \(name)?"])
            }
            try await self.list(["First bree", "Work ginger"])
            // Compared only: the connection's names don't go into the log.
            XCTAssertTrue(before.count == 2 && !before.contains(nil) && self.rows.map(\.target) == before, "The connection or a chat is another one than before")

            try await self.renameWork()
            try await self.list(["First bree", "Studio ginger"])
            try await self.open("Studio")
            let same = try await self.shownAI("Studio")
            XCTAssertEqual(same, ai, "Work's AI is another one than before the files were moved")
            try await self.chooseOnOpenRouter(model: "deepseek/deepseek-v4.1-flash-1017", effort: .low, host: .company("deepinfra"))
            try await self.usesOnOpenRouter(model: "deepseek/deepseek-v4.1-flash-1017", effort: .low, host: .company("deepinfra"))
            try await self.ask("And now, Studio?", answers: 3)

            try await self.please("turn-off-Studio", "Studio being turned off in the menu", 60)
            try await self.wait("the list showing that Studio is off", 60, { self.shown }) { self.state(of: "Studio") == .off }
            try await self.please("turn-on-Studio", "Studio being turned on in the menu", 60)
            try await self.please("each-once", "one process for each assistant after Off and On", 60)
            try await self.open("Studio")
            try await self.ask("And now, Studio? You were off.", answers: 4)

            try await self.create("Home", .tofu, opensChat: true)
            try await self.ask("And now, Home?", answers: 1)
            try await self.list(["First bree", "Studio ginger", "Home tofu"])

            try await self.open("Studio")
            try await self.holds(["What is on today, Work?", "And now, Work?", "And now, Studio?", "And now, Studio? You were off."])
            let studio = try XCTUnwrap(self.store.current), messages = self.store.messages.map(\.text)
            try await self.delete(others: 2)
            try await self.list(["First bree", "Home tofu"])
            await self.keptChat(of: studio, messages)

            try await self.open("First")
            try await self.ask("And now, First? Studio is gone.", answers: 3)
            try await self.holds(["What is on today, First?", "And now, First?", "And now, First? Studio is gone."])
            try await self.open("Home")
            try await self.holds(["And now, Home?"])
            try await self.please("each-once-at-the-end", "one process for each assistant at the end", 30)
        }
    }

    /// Work and Home were made on the computer before this phone was paired.
    func testScanConnectsAll() async {
        await joint {
            try await self.scan()
            try await self.list(["First bree", "Work ginger", "Home tofu"])
            try await self.open("Work")
            try await self.open("Home")
            try await self.open("First")
        }
    }

    /// First, Work and Home: Off and On, then the part that runs Work and Home is killed. Each time all three are back with
    /// their chats, and what was sent to Work in between is answered once. Home is turned off at the computer and stays off
    /// when the Mac app turns the others off and on.
    func testThreeOffAndOn() async {
        await joint {
            let everyone = ["First bree", "Work ginger", "Home tofu"], names = ["First", "Work", "Home"]
            try await self.scan()
            try await self.list(everyone)
            try await self.talk(1, names)

            try await self.open("Work")
            try await self.please("mac-off", "Off in the Mac app", 100)
            let early = "Round 2, Work? You are off."
            self.store.send(Draft(text: early))
            self.note("after Off the iPhone shows: \(self.shown)")
            try await self.please("mac-on-3", "On in the Mac app and all three running", 150)
            try await self.open("Work")
            try await self.answered(early, answers: 2)
            try await self.talk(2, ["First", "Home"])
            try await self.list(everyone)
            try await self.please("each-once", "one process for each assistant after Off and On", 30)

            try await self.please("kill-runner", "the script killing the part that runs Work and Home", 10)
            try await self.please("new-runner", "the Mac app starting that part again", 90)
            try await self.please("mac-running-3", "the Mac app showing that all three run", 90)
            try await self.please("each-once-again", "one process for each assistant after the crash", 60)
            try await self.talk(3, names)

            try await self.please("turn-off-Home", "Home being turned off in the menu", 60)
            try await self.wait("the list showing that Home is off", 60, { self.shown }) { self.state(of: "Home") == .off }
            try await self.please("mac-off-again", "Off in the Mac app with Home off", 100)
            try await self.please("mac-on-2", "On in the Mac app, with First and Work running", 150)
            try await self.talk(4, ["First", "Work"])
            try await self.list(everyone)
            try await self.wait("the list showing that Home is still off", 60, { self.shown }) { self.state(of: "Home") == .off }
            try await self.please("each-once-at-the-end", "Home still without a process, First and Work with one each", 30)
        }
    }

    /// Work is turned off and on again in Briglia's menu, without a pause. The part that runs it was replaced just before, as
    /// after an update, and has Work from the earlier one. The second time it has started Work itself.
    func testOffAndOnAtOnce() async {
        await joint {
            try await self.pairAndCreateWork()
            try await self.ask("Round 1, Work?", answers: 1)
            try await self.please("kill-runner", "the script killing the part that runs Work", 10)
            try await self.please("new-runner", "that part running again", 90)
            for round in 2...3 {
                try await self.please("off-and-on-\(round)-Work", "Work being turned off and on in the menu", 70)
                try await self.please("back-on-\(round)-Work", "Work running again, once", 30)
                try await self.ask("Round \(round), Work?", answers: round)
            }
            try await self.please("each-once", "one process for each assistant", 30)
            try await self.open("First")
            try await self.ask("Round 1, First?", answers: 1)
            try await self.list(["First bree", "Work ginger"])
        }
    }

    /// This iPhone, and a second one that runs `testSecondPhone` in its own simulator. The second one gets Work by itself and
    /// is removed, with its chats, while Work is off. Nothing changes for this iPhone.
    func testTwoPhones() async {
        await joint {
            try await self.scan()
            try await self.list(["First bree"])
            try await self.please("second-phone", "a pairing code for the second iPhone", 40)
            try await self.fact("second-connected", "the second iPhone being connected", 240)
            try await self.create("Work", .ginger, opensChat: true)
            try await self.talk("What is on today, Work?")
            try await self.fact("second-talked", "the second iPhone getting Work without another scan", 240)

            try await self.please("turn-off-Work", "Work being turned off in the menu", 60)
            try await self.wait("the list showing that Work is off", 60, { self.shown }) { self.state(of: "Work") == .off }
            try await self.please("remove-second", "the second iPhone being removed at the computer", 40)
            try await self.fact("second-tried", "the second iPhone losing First's chat", 200)
            try await self.please("turn-on-Work", "Work being turned on in the menu", 60)
            try await self.wait("the list showing that Work is on", 90, { self.shown }) {
                let state = self.state(of: "Work")
                return state == .ready || state == .working
            }

            try await self.open("Work")
            try await self.talk("Are you back, Work?")
            try await self.open("First")
            try await self.talk("And you, First?")
            try await self.please("second-is-out", "First and Work having one iPhone left", 120)
            try await self.fact("second-erased", "the second iPhone losing Work's chat too", 200)
            try await self.list(["First bree", "Work ginger"])
        }
    }

    /// The second iPhone of `testTwoPhones`. Once it is removed it can't get through to Work, and both chats go.
    func testSecondPhone() async {
        await joint {
            try await self.wait("the code for the second iPhone", 240) { self.exists("did-second-phone") }
            try await self.scan("pairing-code-second")
            try await self.list(["First bree"])
            let first = try XCTUnwrap(self.store.current?.id)
            try self.leave("fact-second-connected")
            try await self.wait("Work getting into the second iPhone's list by itself", 240, { self.shown }) { self.state(of: "Work") != nil }
            try await self.list(["First bree", "Work ginger"])
            try await self.open("Work")
            try await self.talk("Hello from the other phone, Work?")
            let work = try XCTUnwrap(self.store.current?.id)
            try self.leave("fact-second-talked")

            try await self.wait("this iPhone being removed at the computer", 300) { self.exists("did-remove-second") }
            try await self.wait("First's chat being erased", 150, { self.chats }) { !self.store.assistants.contains { $0.id == first } }
            // Work is off and has not heard of it. Whatever this iPhone still sends there, Work must not answer.
            let sent = self.store.assistants.first { $0.id == work }?.chatTarget.map { chat in
                self.store.selectChat(chat) && self.store.send(Draft(text: "Let me in, Work?"), to: chat)
            }
            self.note("Work's chat on the removed iPhone takes a message: \(sent.map { "\($0)" } ?? "there is no chat")")
            try self.leave("fact-second-tried")
            try await self.wait("Work being on again", 150) { self.exists("did-turn-on-Work") }
            try await self.wait("Work's chat being erased as well", 150, { self.chats }) { self.store.assistants.isEmpty }
            try self.leave("fact-second-erased")
        }
    }

    /// Who is on the two computers at the end of `testTwoComputers`, and what was asked in each chat.
    private nonisolated static let two: [(main: String, list: [String], chats: [(name: String, questions: [String])])] = [
        ("First", ["First bree", "Work ginger"], [("First", ["Round 1, First?", "Round 2, First?"]), ("Work", ["Round 1, Work?", "Round 2, Work?"])]),
        ("Nora", ["Nora hugo", "Office ginger"], [("Nora", ["Round 1, Nora?", "Round 2, Nora?"]), ("Office", ["Round 1, Office?", "And now, Office?"])]),
    ]

    /// One iPhone and two computers that know nothing of each other, each with a relay of its own. The second one's main
    /// assistant is Nora. The list keeps them apart, every answer arrives in its own chat, and what happens on one computer
    /// changes nothing on the other. `testTwoComputersAgain` goes on from here, after the app was closed.
    func testTwoComputers() async {
        await joint {
            try await self.pairAndCreateWork()
            try await self.scan("pairing-code-second", of: "Nora")
            try await self.turn(to: "Nora")
            try await self.list(["Nora hugo"])
            try await self.turn(to: "First")
            try await self.list(["First bree", "Work ginger"])
            try self.namesOfBoth()

            // All three questions are out before anyone looks at an answer.
            let early = [("First", "First"), ("First", "Work"), ("Nora", "Nora")]
            for (computer, name) in early {
                try await self.go(computer, name)
                self.store.send(Draft(text: "Round 1, \(name)?"))
            }
            for (computer, name) in early {
                try await self.go(computer, name)
                try await self.answered("Round 1, \(name)?", answers: 1)
            }

            // Work's chat is the open one while the second computer gets an assistant with a character that Work has too.
            try await self.go("First", "Work")
            let all = Set(AssistantCharacter.allCases)
            let here = try await self.offered()
            XCTAssertEqual(here, all.subtracting([.bree, .ginger]), "New assistant on First's computer: the free characters")
            try await self.turn(to: "Nora")
            let there = try await self.offered()
            XCTAssertEqual(there, all.subtracting([.hugo]), "New assistant on Nora's computer: the free characters")
            try await self.create("Office", .ginger)
            XCTAssertEqual(self.store.current?.name, "Work", "The open chat after a new assistant on the other computer")
            try await self.list(["Nora hugo", "Office ginger"])
            try await self.turn(to: "First")
            try await self.list(["First bree", "Work ginger"])
            try await self.go("Nora", "Office")
            try await self.ask("Round 1, Office?", answers: 1)

            try await self.please("beside-off", "Briglia being turned off on Nora's computer", 120)
            let office = try XCTUnwrap(self.store.target)
            self.store.send(Draft(text: "And now, Office?"))
            // Nora's chat gets no message. The app notices her silence alone only after a minute.
            try await self.wait("Nora's computer being shown as not reachable", 150, { self.shown }) {
                guard let computer = self.computer(in: self.panel) else { return false }
                return computer.unreachable && computer.rows.count == 2 && computer.rows.allSatisfy { $0.state == .unreachable }
            }
            for name in ["First", "Work"] {
                try await self.go("First", name)
                try await self.ask("Round 2, \(name)?", answers: 2)
            }
            try await self.list(["First bree", "Work ginger"])
            XCTAssertTrue(self.store.selectChat(office), "Office's chat: it can't be opened while its computer is off")
            let last = try XCTUnwrap(self.store.messages.last { $0.sender == .user })
            XCTAssertTrue(last.text == "And now, Office?" && [Delivery.sending, .waiting, .sent].contains(last.delivery),
                          "Office's chat: the message isn't waiting (\(last.delivery))")

            try await self.please("beside-on", "Briglia running again on Nora's computer", 150)
            try await self.turn(to: "Nora")
            // It asks a silent computer once a minute.
            try await self.wait("Nora's computer being shown as reachable again", 90, { self.shown }) {
                guard let computer = self.computer(in: self.panel) else { return false }
                return !computer.unreachable && computer.rows.allSatisfy { [.ready, .working].contains($0.state) }
            }
            try await self.go("Nora", "Office")
            try await self.answered("And now, Office?", answers: 2)
            try await self.go("Nora", "Nora")
            try await self.ask("Round 2, Nora?", answers: 2)
            try await self.bothAsTheyShouldBe()
            XCTAssertEqual(self.store.current?.name, "Office", "The chat that is open when the app is closed")
            try await self.openChatIsOnDisk()
        }
    }

    /// The app was closed after `testTwoComputers` and is opened again. Then Nora's computer is removed from this iPhone, and
    /// its chats are kept.
    func testTwoComputersAgain() async {
        await joint {
            try await self.wait("Office's chat being the open one again", 30, { "open: \(self.store.current?.name ?? "no chat"); \(self.chats)" }) {
                self.store.stateKnown && self.store.current?.name == "Office"
            }
            try await self.bothAsTheyShouldBe()
            try self.namesOfBoth()

            var kept: [(Assistant, [String])] = []
            for name in ["Nora", "Office"] {
                try await self.go("Nora", name)
                let assistant = try XCTUnwrap(self.store.current)
                kept.append((assistant, self.store.messages.map(\.text)))
            }
            try await self.removeComputer()
            for (assistant, messages) in kept { await self.keptChat(of: assistant, messages) }

            try await self.turn(to: "First")
            try await self.list(["First bree", "Work ginger"])
            for name in ["First", "Work"] {
                try await self.go("First", name)
                XCTAssertNil(self.panel.subtitle, "\(name)'s chat: it names the computer although only one is left")
                try await self.ask("Round 3, \(name)?", answers: 3)
                try await self.holds(["Round 1, \(name)?", "Round 2, \(name)?", "Round 3, \(name)?"])
            }
            try await self.please("beside-forgot", "Nora and Office having no iPhone left, First and Work still having this one", 90)
        }
    }

    /// First and Work run in a Terminal, and the Mac app takes them over. Work is answering a question meanwhile: it finishes
    /// that first. First goes on in the app at once, and no question is answered twice.
    func testMoveIntoApp() async {
        await joint {
            try await self.moveWhileWorkIsBusy()
            try await self.open("First")
            try await self.ask("Round 2, First?", answers: 2)

            try await self.open("Work")
            XCTAssertEqual(self.count(.assistant, Self.answer), 1, "Work's chat: an answer came before it was given")
            try self.leave("please-answer-Work")
            try await self.answered(Self.slow("Work"), answers: 2)
            // Work closes now, to start again under the app. Whichever of the two gets this one, it is answered once.
            try await self.ask("Right after, Work?", answers: 3)
            try await self.please("mac-running-2", "the Mac app showing that both run", 240)
            try await self.please("new-runner", "the part that runs Work being the app's", 30)
            try await self.please("each-once", "one process for each assistant after the move", 30)
            try await self.ask("Round 3, Work?", answers: 4)
            try await self.list(["First bree", "Work ginger"])
        }
    }

    /// As `testMoveIntoApp`, but Off is pressed while Work is still answering. All of it ends at once and stays off. On brings
    /// both back. Off ends a task as /stop does: Work doesn't take the question up again by itself, but it still has it in
    /// its memory when the next one comes. The script compares the questions that reached Work's AI.
    func testOffDuringMove() async {
        await joint {
            try await self.moveWhileWorkIsBusy()
            try await self.please("mac-off", "Off in the Mac app while Work is at work", 100)
            try await self.please("nothing-runs", "every program of Briglia having ended", 10)
            try await self.please("mac-still-off", "the Mac app showing that all of them stay off", 120)
            try await self.please("mac-on-2", "On in the Mac app and both running", 150)
            try await self.please("new-runner", "the part that runs Work being the app's", 30)
            try await self.please("each-once", "one process for each assistant after On", 30)

            try await self.open("Work")
            let again = try await self.readAgain().working
            XCTAssertEqual(again, false, "Work: it took the stopped question up again by itself")
            XCTAssertEqual(self.count(.assistant, Self.answer), 1, "Work's chat: the stopped question got an answer")
            // The stand-in AI sees the old question in Work's memory and would wait for this once more.
            try self.leave("please-answer-Work")
            try await self.ask("Round 2, Work?", answers: 2)
            XCTAssertEqual(self.count(.user, Self.slow("Work")), 1, "Work's chat: the stopped question is there once")
            try await self.open("First")
            try await self.ask("Round 2, First?", answers: 2)
            try await self.list(["First bree", "Work ginger"])
        }
    }

    /// The user stops using the Mac app, which ends every assistant, and goes on with `briglia daemon --all` in a Terminal, as
    /// the app's last page says. Home was turned off before and stays off. Later that ends with Control-C, and the app turns
    /// Briglia on again. Each time First and Work are back with their chats, and what was sent in between is answered once.
    func testLeaveApp() async {
        await joint {
            let everyone = ["First bree", "Work ginger", "Home tofu"], names = ["First", "Work"]
            try await self.scan()
            try await self.list(everyone)
            try await self.talk(1, names)
            try await self.please("turn-off-Home", "Home being turned off in the menu", 60)
            try await self.wait("the list showing that Home is off", 60, { self.shown }) { self.state(of: "Home") == .off }

            try await self.open("Work")
            try await self.please("mac-leave", "Stop using the app in the Mac app", 200)
            try await self.please("nothing-runs", "every program of Briglia having ended", 10)
            let first = "Round 2, Work? The app is gone."
            self.store.send(Draft(text: first))
            try await self.please("in-terminal", "a Terminal with briglia daemon --all", 60)
            try await self.please("each-once", "First and Work running once in the Terminal, and Home not", 100)
            try await self.open("Work")
            try await self.answered(first, answers: 2)
            try await self.open("First")
            try await self.ask("Round 2, First?", answers: 2)
            try await self.list(everyone)
            // Until the Briglia in the Terminal has sent its first list, the app says "Not known yet".
            try await self.wait("the list showing that Home is still off", 60, { self.shown }) { self.state(of: "Home") == .off }

            try await self.open("Work")
            try await self.please("back-in-app", "the Terminal being closed and the Mac app starting", 90)
            let second = "Round 3, Work? The Terminal is gone."
            self.store.send(Draft(text: second))
            try await self.please("mac-running-2", "the Mac app turning First and Work on", 240)
            try await self.please("each-once-again", "First and Work running once under the app, and Home not", 30)
            try await self.open("Work")
            try await self.answered(second, answers: 3)
            try await self.open("First")
            try await self.ask("Round 3, First?", answers: 3)
            try await self.list(everyone)
        }
    }

    /// First is open in a Terminal window, and Work runs in the background because of it. `briglia daemon --all` in a second
    /// window waits until Work has answered. Then Work runs there, and First stays in its window. When that one is closed,
    /// the second window runs First too.
    func testBesideFirst() async {
        await joint {
            try await self.pairAndCreateWork()
            try await self.talk(1, ["First", "Work"])
            self.store.send(Draft(text: Self.slow("Work")))
            try await self.wait("Work being at work", 60) { self.exists("asked-Work") }
            try await self.please("window-second", "the second window waiting for Work", 60)
            XCTAssertEqual(self.count(.assistant, Self.answer), 1, "Work's chat: an answer came before it was given")
            try self.leave("please-answer-Work")
            try await self.answered(Self.slow("Work"), answers: 2)
            try await self.please("window-has-them", "Work running in the second window", 120)
            try await self.ask("Round 3, Work?", answers: 3)
            try await self.open("First")
            try await self.ask("Round 2, First?", answers: 2)

            try await self.please("window-close-first", "the second window running First as well", 170)
            try await self.open("First")
            try await self.ask("Round 3, First?", answers: 3)
            try await self.open("Work")
            try await self.ask("Round 4, Work?", answers: 4)
            try await self.list(["First bree", "Work ginger"])
        }
    }

    /// First and Work run in a Terminal when everything on the computer ends at once, as in a power cut. Then the Mac app
    /// turns them on. Both are back with their chats, and what was sent to Work in between is answered once.
    func testPowerCut() async {
        await joint {
            try await self.pairAndCreateWork()
            try await self.talk(1, ["First", "Work"])
            try await self.please("power-cut", "everything on the computer ending at once", 60)
            let early = "Round 2, Work? You have no power."
            self.store.send(Draft(text: early))
            try await self.please("mac-running-2", "the Mac app turning both on", 240)
            try await self.open("Work")
            try await self.answered(early, answers: 2)
            try await self.open("First")
            try await self.ask("Round 2, First?", answers: 2)
            try await self.please("new-runner", "the part that runs Work being the app's", 30)
            try await self.please("each-once", "one process for each assistant after the power cut", 30)
            try await self.list(["First bree", "Work ginger"])
        }
    }

    /// Home is deleted in Briglia's menu while the Mac app runs First, Work and Home. Then everything on the computer ends at
    /// once, as in a power cut, and the Mac app is opened again. First and Work come back by themselves with their chats, what was
    /// sent to Work in between is answered once, and nothing of Home is left. Off and On still work afterwards.
    func testDeleteOutsideThenRestart() async {
        await joint {
            let rest = ["First bree", "Work ginger"]
            try await self.scan()
            try await self.list(rest + ["Home tofu"])
            try await self.talk(1, ["First", "Home", "Work"])

            try await self.please("delete-outside-Home", "Home being deleted in the menu", 120)
            self.note("after the deletion the iPhone shows: \(self.shown)")
            try await self.please("power-cut-in-app", "everything on the computer ending at once", 60)
            let early = "Round 2, Work? You have no power."
            self.store.send(Draft(text: early))
            try await self.please("mac-running-2", "First and Work coming back by themselves", 300)
            try await self.please("each-once", "one process for each assistant after the power cut", 30)
            try await self.open("Work")
            try await self.answered(early, answers: 2)
            try await self.open("First")
            try await self.ask("Round 2, First?", answers: 2)
            try await self.list(rest)
            try await self.please("forgotten-Home", "the computer having no entry for Home any more", 10)

            try await self.please("mac-off", "Off in the Mac app", 100)
            try await self.please("nothing-runs", "First and Work both being off", 10)
            try await self.please("mac-on-2", "On in the Mac app and both running", 150)
            try await self.please("each-once-again", "one process for each assistant after Off and On", 30)
            try await self.talk(3, ["First", "Work"])
            try await self.list(rest)
        }
    }

    /// What everybody goes through who has Briglia today. First runs with the released version, which then updates itself.
    /// The connection, the chat, the AI and the key stay, nothing is answered again, and with one assistant the app shows
    /// nothing new but the button. Then come the first New assistant, the released version put back by hand, and the new
    /// one again.
    func testFromReleased() async {
        await joint {
            try await self.scan()
            let released = try await self.version(otherThan: "")
            try await self.newAssistant(.update, "New assistant asking for an update of Briglia", 60)
            try await self.ask("What is on today, First?", answers: 1)
            try await self.askWithPhoto("And now, First?", answers: 2)
            let before = try await self.kept()

            try await self.please("update", "Briglia updating itself", 300)
            let new = try await self.version(otherThan: released)
            try await self.list(["First bree"])
            let panel = self.panel
            XCTAssertTrue(panel.sections.count == 1 && panel.subtitle == nil && panel.canForgetCurrent,
                          "After the update: with one assistant the app shows more than the new button")
            let after = try await self.kept()
            self.compare(after, with: before, "After the update")
            XCTAssertEqual(after.messages, before.messages, "After the update: First's chat is another one")
            try await self.ask("And now, First?", answers: 3, times: 2)

            // The Mac app starts Briglia once more by itself before that, when nothing is going on.
            try await self.newAssistant(nil, "New assistant being possible after the update", 180)
            try await self.create("Work", .ginger, opensChat: true)
            try await self.list(["First bree", "Work ginger"])
            try await self.ask("What is on today, Work?", answers: 1)
            try await self.open("First")
            try await self.ask("And now, First?", answers: 4, times: 3)

            try await self.please("old-program", "the released version put back by hand", 240)
            _ = try await self.version(otherThan: new)
            try await self.ask("And now, First?", answers: 5, times: 4)
            try await self.newAssistant(.update, "New assistant asking for an update of Briglia again", 60)
            XCTAssertNotNil(self.state(of: "Work"), "With the released version back: Work is no longer in the list")

            try await self.please("new-program", "the new version put back", 300)
            _ = try await self.version(otherThan: released)
            try await self.list(["First bree", "Work ginger"])
            try await self.ask("And now, First?", answers: 6, times: 5)
            self.compare(try await self.kept(), with: before, "At the end")
            try await self.open("Work")
            try await self.ask("And now, Work?", answers: 2)
        }
    }

    /// The version of the app that testers have today was connected and had this chat (`JointOldAppTests` in its own
    /// source). This one was installed over it. The connection and the chat are there without a new code, and it goes on
    /// from there to the first New assistant.
    func testAfterBuildSeven() async {
        await joint {
            try await self.wait("First's chat being there without a new code", 90, { "\(self.chats); \(self.store.messages.count) messages" }) {
                guard self.store.stateKnown, let current = self.store.current, current.name == "First" else { return false }
                return !current.state.isDisconnected && !self.store.messages.isEmpty
            }
            let said = self.store.messages.filter { $0.origin == .reply && $0.attachments.isEmpty }.map { "\($0.sender): \($0.text)" }
            XCTAssertEqual(said, ["user: What is on today, First?", "assistant: " + Self.answer, "user: And now, First?", "assistant: " + Self.answer,
                                  "user: And now, First?", "assistant: " + Self.answer], "First's chat: it isn't what the app before had")
            let files = self.store.messages.flatMap(\.attachments)
            let kept = files.filter {
                guard case .file(let file) = $0.kind, case .kept(let place) = file.state else { return false }
                return FileManager.default.fileExists(atPath: place.path)
            }
            XCTAssertTrue(files.count == 1 && kept.count == 1, "First's chat: the photo isn't there as before (\(files.count), kept \(kept.count))")
            try await self.list(["First bree"])
            try await self.ask("And now, First?", answers: 4, times: 3)
            try await self.newAssistant(nil, "New assistant being possible", 180)
            try await self.create("Work", .ginger, opensChat: true)
            try await self.list(["First bree", "Work ginger"])
            try await self.ask("What is on today, Work?", answers: 1)
            try await self.ask("And now, Work?", answers: 2)
            try await self.open("First")
            try await self.ask("And now, First?", answers: 5, times: 4)
        }
    }

    /// Briglia was 0.2.86 with two assistants: Work was made there in the menu, with a bot and an AI of its own. After the
    /// update the script notes what each does without a restart, and this what the iPhone shows. Then everything on the
    /// computer ends at once and is started again, as when it restarts. From then on Work has to be like any other
    /// assistant: it is in the list, knows its conversation, and is renamed, gets another AI and is deleted here.
    func testFromReleasedSeveral() async {
        await joint {
            let before = try await self.updateBoth()
            await self.lookAround("without a restart")
            try await self.firstIsAs(before, "After the update")
            try await self.talk("Round 1, First?")
            try await self.please("ask-both-1", "both answering in Telegram after the update", 120)

            try await self.please("computer-restarts", "both running again after the restart", 260)
            try await self.firstIsAs(before, "After the restart")
            await self.lookAround("after the restart")
            try await self.list(["First bree", "Work ginger"])
            try await self.please("ask-both-2", "both answering in Telegram after the restart", 120)
            try await self.open("Work")
            try await self.talk("Round 1, Work?")

            try await self.renameWork()
            try await self.list(["First bree", "Studio ginger"])
            try await self.changeAIOfWork()
            try await self.delete()
            try await self.list(["First bree"])
            try await self.open("First")
            try await self.talk("Round 2, First?")
        }
    }

    /// The same start, and then nobody restarts anything. Every part is tried, also when one before it did not work: the
    /// failure names all that didn't.
    func testFromReleasedSeveralWithoutRestart() async {
        await joint {
            let before = try await self.updateBoth()
            try await self.firstIsAs(before, "After the update")
            await self.lookAround("without a restart")
            await self.also("First's chat") { try await self.talk("Round 1, First?") }
            await self.also("Telegram") { try await self.please("ask-both-1", "both answering in Telegram after the update", 120) }
            await self.also("Off and On in the menu") {
                try await self.please("menu-off-and-on", "Work being turned off and on in the menu", 200)
                try await self.please("ask-both-2", "both answering in Telegram after that", 120)
            }
            await self.also("Work in the list") { try await self.list(["First bree", "Work ginger"]) }
            await self.also("Work's chat") {
                try await self.open("Work")
                try await self.talk("Round 1, Work?")
            }
            await self.also("Work's new name") {
                try await self.open("Work")
                try await self.renameWork()
                try await self.list(["First bree", "Studio ginger"])
            }
            await self.also("Work's new AI") { try await self.changeAIOfWork() }
            await self.also("deleting Work") {
                guard ["Work", "Studio"].contains(self.store.current?.name) else { throw Stop(text: "Work's chat isn't open") }
                try await self.delete()
                try await self.list(["First bree"])
            }
            await self.also("New assistant") {
                try await self.create("Home", .tofu, opensChat: true)
                try await self.talk("Round 1, Home?")
            }
            await self.also("First's chat at the end") {
                try await self.open("First")
                try await self.talk("Round 2, First?")
            }
        }
    }

    /// The same start. The Mac app is opened for the first time after the update, while 0.2.86's own part still runs Work.
    func testFromReleasedSeveralNewApp() async {
        await joint { try await self.updateBesideTheApp(isOpen: false) }
    }

    /// The Mac app ran First already with 0.2.86, as for everyone who used the app and made Work in the menu.
    func testFromReleasedSeveralInApp() async {
        await joint { try await self.updateBesideTheApp(isOpen: true) }
    }

    // MARK: steps

    /// Until the Mac restarts, its app can only say that it has to. First and Work go on meanwhile, also when On is pressed
    /// all the same. After the restart the app runs both: Work is turned off and on, gets another name and another AI there,
    /// and then both are turned off and on.
    private func updateBesideTheApp(isOpen: Bool) async throws {
        let before = try await updateBoth(), model = "deepseek/deepseek-v4.1-flash-1214"
        if !isOpen { try await please("open-app", "the Mac app being opened beside them", 30) }
        try await please("mac-beside", "the Mac app saying that the Mac has to be restarted", 200)
        try await firstIsAs(before, "Beside the old runner")
        try await list(["First bree", "Work ginger"])
        try await bothAnswer(1)
        try await please("mac-too-early", "On being pressed before the restart", 200)
        try await bothAnswer(2)
        try await please("nothing-changed", "both still running as after the update", 30)

        try await please("computer-restarts", "both running again after the restart", 260)
        try await firstIsAs(before, "After the restart")
        try await list(["First bree", "Work ginger"])
        try await bothAnswer(3)

        try await please("menu-off-and-on", "Work being turned off and on in the menu", 200)
        try await please("mac-name", "Work's new name in the Mac app", 200)
        try await list(["First bree", "Studio tofu"])
        try await please("mac-ai", "Studio's new AI in the Mac app", 200)
        try await open("Studio")
        try await wait("Studio showing the AI that it got in the Mac app", Self.question, { self.ai }) {
            let active = AIChoiceEntry(store: self.store)?.context?.active
            return active?.model == model && active?.effort == .high
        }
        try await bothAnswer(4, "Studio")

        try await please("mac-off", "Off in the Mac app", 100)
        try await please("nothing-runs", "First and Studio both being off", 30)
        try await please("mac-still-off", "both still off when the Mac app looks again", 100)
        try await please("mac-on-2", "On in the Mac app and both running", 150)
        try await please("each-once", "one process for each assistant after Off and On", 30)
        try await bothAnswer(5, "Studio")
        let studio = try await shownAI("Studio")
        try await open("First")
        let first = try await shownAI("First")
        // The Mac app's list is compared with this at the end.
        try JSONEncoder().encode(["First": first, "Studio": studio]).write(to: XCTUnwrap(Self.exchange).appendingPathComponent("shown-ai"))
    }

    /// Both are asked here and in Telegram. The script counts what reached the AI: each question once.
    private func bothAnswer(_ round: Int, _ added: String = "Work") async throws {
        for (name, asked) in [("First", "First"), (added, "Work")] {
            try await open(name)
            try await talk("Round \(round), \(asked)?")
        }
        try await please("ask-both-\(round)", "both answering in Telegram, round \(round)", 120)
    }

    /// First runs with the released version and is connected. Work is made there, then both are updated together. Returns
    /// what First had before.
    private func updateBoth() async throws -> Kept {
        try await scan()
        let released = try await version(otherThan: "")
        try await talk("What is on today, First?")
        let before = try await kept()
        try await please("make-Work", "Work being made with the released version", 420)
        try await please("update-both", "Briglia updating itself and both assistants", 600)
        _ = try await version(otherThan: released)
        return before
    }

    /// First's connection, AI, key and chat are still there. The chat may go on after what it had.
    private func firstIsAs(_ before: Kept, _ when: String) async throws {
        try await open("First")
        let now = try await kept()
        compare(now, with: before, when)
        XCTAssertTrue(now.messages.starts(with: before.messages), "\(when): First's chat lost something")
    }

    /// For the log only: what the iPhone shows of Work, for up to a minute, and whether New assistant is possible.
    private func lookAround(_ when: String) async {
        let began = Date()
        try? await wait("the iPhone reaching Work \(when)", 60, { self.shown }) { [.ready, .working].contains(self.state(of: "Work")) }
        note("noted: \(when) the iPhone shows after \(Int(Date().timeIntervalSince(began))) seconds: \(shown); New assistant is " +
             (computer(in: panel)?.creation != nil ? "possible" : "not possible"))
    }

    /// One part of a run that goes on when it fails.
    private func also(_ part: String, _ steps: () async throws -> Void) async {
        do {
            try await steps()
            note("noted: \(part): works")
        } catch {
            note("noted: \(part): does not work")
            XCTFail("\(part): " + ((error as? Stop)?.text ?? "\(error)"))
        }
    }

    /// Work's settings page: another name, and the computer's confirmation.
    private func renameWork() async throws {
        let page = try await settings()
        try await wait("Save on Work's settings page", Self.question, { "\(page.state)" }) {
            page.reconcile()
            page.rename("Studio")
            guard let button = page.applyButton else { return false }
            await page.apply(button)
            return page.hasRequest
        }
        try await wait("the computer's confirmation of the new name", Self.question, { "\(page.state)" }) {
            page.reconcile()
            if case .rejected(let code) = page.state { throw Stop(text: "The new name: the computer refused it (\(code))") }
            return page.state == .applied
        }
    }

    /// Work has the model and the effort that it got in Telegram, and gets others in its chat.
    private func changeAIOfWork() async throws {
        let first = "deepseek/deepseek-v4.1-flash-1017", second = "deepseek/deepseek-v4.1-flash-1214"
        try await wait("Work's AI in its chat", Self.question, { self.ai }) { AIChoiceEntry(store: self.store)?.context?.active != nil }
        let active = AIChoiceEntry(store: store)?.context?.active
        XCTAssertTrue(active?.model == first && active?.effort == .low, "Work's AI: it isn't the one that it got before the update (\(ai))")
        try await chooseOnOpenRouter(model: second, effort: .high, host: .company("deepinfra"))
        try await usesOnOpenRouter(model: second, effort: .high, host: .company("deepinfra"))
        try await talk("Round 2, Work?")
    }

    /// Work's chat shows this choice as the one in use.
    private func usesOnOpenRouter(model: String, effort: PickerEffort, host: PickerHost) async throws {
        try await wait("Work showing its new AI", Self.question, { self.ai }) {
            guard let entry = AIChoiceEntry(store: self.store) else { return false }
            if entry.status == .failed || entry.status == .stale { throw Stop(text: "Work's AI: the computer refused the choice (\(self.ai))") }
            guard let provider = entry.context?.active, let row = provider.models.first(where: { $0.id == provider.model }) else { return false }
            return provider.id == "openrouter" && row.id == model && provider.effort == effort && row.host == host
        }
    }

    /// What an update must leave as it was. The connection and the key are compared, never written into a log.
    private struct Kept { let connection: [String?], messages: [String], ai: [String?], key: String? }

    private func kept() async throws -> Kept {
        let remote = try await readAgain(), chat = store.target
        // What Briglia says by itself, such as a notice, is no part of the conversation.
        let messages = store.messages.filter { $0.origin == .reply }.map { "\($0.sender): \($0.text) (files: \($0.attachments.count))" }
        return Kept(connection: [chat?.assistant, chat?.pairing, chat?.chat], messages: messages,
                    ai: [remote.route.provider, remote.route.model, remote.route.effort], key: remote.entry("openrouter")?.keyLastFour)
    }

    private func compare(_ now: Kept, with before: Kept, _ when: String) {
        XCTAssertTrue(before.connection.allSatisfy { $0 != nil } && now.connection == before.connection,
                      "\(when): First's connection or its chat is another one")
        XCTAssertTrue(before.ai.allSatisfy { $0 != nil }, "First's AI: the released version doesn't say it")
        XCTAssertEqual(now.ai, before.ai, "\(when): First has another AI")
        XCTAssertTrue(before.key != nil && now.key == before.key, "\(when): the saved key is another one")
    }

    /// The computer's version as the app shows it, once it is another one than that.
    private func version(otherThan old: String) async throws -> String {
        func shown() -> String { store.assistants.first { $0.name == "First" }?.version ?? "" }
        try await wait("the app showing the computer's version", 90, { "it shows \(shown())" }) { !shown().isEmpty && shown() != old }
        return shown()
    }

    /// New assistant is grey with that reason, or can be tapped (nil). As in the list, there is a reason only without the
    /// button. What it said on the way goes into the log.
    private func newAssistant(_ wanted: AssistantObstacle?, _ step: String, _ seconds: Double) async throws {
        let ui = ChatPresentation()
        func shown() -> (button: Bool, why: AssistantObstacle?) {
            guard let section = panel.sections.first else { return (false, nil) }
            if ui.drawerAction(section, in: store) != nil { return (true, nil) }
            return (false, AssistantObstacle(creatingOn: section, in: store))
        }
        func word() -> String { shown().button ? "can be tapped" : Self.word(shown().why) }
        try await wait(step, seconds, { word() + "; " + self.whyNot }) {
            self.note("New assistant: " + word())
            let now = shown()
            return now.button == (wanted == nil) && now.why == wanted
        }
    }

    /// A small photo with a question under it, sent from the field as a person does it.
    private func askWithPhoto(_ question: String, answers: Int) async throws {
        let size = CGSize(width: 64, height: 64), format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let photo = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.8) { context in
            UIColor.orange.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        let file = PickedFile(data: photo, name: "photo.jpg", mime: "image/jpeg", kind: .photo, dimensions: "64x64")
        guard store.attachPrepared(file, place: store.beginPicking()) else { throw Stop(text: "The photo: the field did not take it") }
        store.composerText = question
        try await wait("the photo and its text in the field", 10) {
            self.store.composer.files.count == 1 && self.store.composerText == question
        }
        store.sendComposed()
        try await answered(question, answers: answers)
        XCTAssertEqual(store.messages.filter { $0.sender == .user && !$0.attachments.isEmpty }.count, 1, "First's chat: the photo is there once")
    }

    /// Every chat on this iPhone, also of a computer that is no longer in the list.
    private var chats: String { store.assistants.map { "\($0.name) \($0.state)" }.joined(separator: ", ") }

    /// What the other iPhone's test has done.
    private func fact(_ name: String, _ step: String, _ seconds: Double) async throws {
        try await wait(step, seconds) { self.exists("fact-" + name) }
    }

    /// One question and its answer. Another iPhone may be writing in the same chat, so nothing else is counted.
    private func talk(_ question: String) async throws {
        store.send(Draft(text: question))
        try await wait("the answer to \"\(question)\"", 90, { "\(self.store.messages.count) messages in the chat" }) {
            guard let asked = self.store.messages.lastIndex(where: { $0.sender == .user && $0.text == question }) else { return false }
            return self.store.messages[asked...].contains { $0.sender == .assistant && $0.text == Self.answer }
        }
        XCTAssertEqual(count(.user, question), 1, "The chat: \"\(question)\" is there once")
    }

    private func state(of name: String) -> AssistantPanel.State? { rows.first { $0.name == name }?.state }

    /// One question in each of these chats.
    private func talk(_ round: Int, _ names: [String]) async throws {
        for name in names {
            try await open(name)
            try await ask("Round \(round), \(name)?", answers: round)
        }
    }

    /// The next steps are about the computer whose main assistant has this name.
    private func turn(to name: String) async throws {
        main = name
        try await wait("\(name)'s computer being in the list", Self.question, { "\(self.panel.sections.count) parts" }) {
            self.place = self.panel.sections.first { section in
                guard case .computer = section.id else { return false }
                return section.rows.first?.name == name
            }?.id
            return self.place != nil
        }
    }

    private func go(_ computer: String, _ name: String) async throws {
        if place == nil || main != computer { try await turn(to: computer) }
        try await open(name)
    }

    /// Each computer has its own assistants, and each of the four chats its own questions and answers.
    private func bothAsTheyShouldBe() async throws {
        for computer in Self.two {
            try await turn(to: computer.main)
            try await list(computer.list)
            for chat in computer.chats {
                try await open(chat.name)
                try await holds(chat.questions)
            }
        }
    }

    /// The app keeps the open chat in its settings, and the system writes those to the disk only some seconds after a change.
    /// The next test installs the app again, and what isn't written by then is lost. Someone who just closes the app doesn't
    /// install it again.
    private func openChatIsOnDisk() async throws {
        let app = try XCTUnwrap(Bundle.main.bundleIdentifier)
        let file = URL.libraryDirectory.appending(path: "Preferences/\(app).plist")
        func saved() -> String? {
            guard let data = try? Data(contentsOf: file),
                  let all = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
            return all["openChat"] as? String
        }
        func name() -> String {
            let id: String? = saved()
            return store.assistants.first { $0.id == id }?.name ?? "no chat"
        }
        try await wait("the open chat being on the disk", 60, { "there: \(name())" }) { saved() == self.store.currentID }
    }

    /// The open chat has these questions, each with its answer, and nothing else.
    private func holds(_ questions: [String]) async throws {
        let name = store.current?.name ?? "no assistant", wanted = questions.flatMap { [$0, Self.answer] }
        func said() -> [String] { store.messages.filter { $0.origin == .reply }.map(\.text) }
        try await wait("\(name)'s chat having all its texts", 30, { "\(said().count) of \(wanted.count)" }) { said().count >= wanted.count }
        XCTAssertEqual(said(), wanted, "\(name)'s chat: it isn't just its own questions with their answers")
    }

    /// Two computers in the list, each with the name that the script found there, and the open chat says on which one it is.
    /// When both have the same name, the app numbers them. The names don't go into the log.
    private func namesOfBoth() throws {
        let file = try XCTUnwrap(Self.exchange).appendingPathComponent("computer-names")
        let real = try JSONDecoder().decode([String].self, from: Data(contentsOf: file))
        let panel = self.panel
        var shown: [String] = []
        for (computer, name) in zip(Self.two.map { $0.main }, real) {
            let section = panel.sections.first { $0.rows.first?.name == computer }
            shown.append(section?.name ?? "")
            let good = real[0] == real[1] ? ["\(name) · 1", "\(name) · 2"] : [name]
            XCTAssertTrue(good.contains(shown.last ?? ""), "The list: \(computer)'s computer has another name than it should")
        }
        XCTAssertTrue(shown.count == 2 && shown[0] != shown[1] && panel.sections.count == 2, "The list: the two computers can't be told apart")
        let open = panel.sections.first { $0.rows.contains(where: \.selected) }?.name
        XCTAssertTrue(open != nil && panel.subtitle == open, "The chat: it doesn't say on which computer it is")
    }

    /// The characters that New assistant offers on this computer. The form is closed again.
    private func offered() async throws -> Set<AssistantCharacter> {
        let ui = ChatPresentation()
        try await wait("New assistant on \(main)'s computer", Self.question, { self.shown + "; " + self.whyNot }) {
            let panel = self.panel
            guard let section = self.computer(in: panel), let action = ui.drawerAction(section, in: self.store) else { return false }
            return ui.create(action, panel: panel, in: self.store)
        }
        guard let page = ui.page, case .creation(_, let form) = page.content else { throw Stop(text: "New assistant: the form did not open") }
        try await wait("the form for \(main)'s computer", Self.question, { self.facts(form) }) {
            ui.reconcile(in: self.store)
            return form.state == .editing
        }
        let free = Set(form.free)
        ui.dismiss(page)
        ui.didDismiss(in: store)
        return free
    }

    /// "Remove this computer" on the settings page of the open chat. The chats are kept.
    private func removeComputer() async throws {
        let ui = ChatPresentation(), buttons = ComputerDisconnectControls()
        try await wait("Remove this computer on the settings page", Self.question, { self.shown }) {
            if ui.page == nil { ui.open(.settings(nil), from: ChatOrigin(self.store), in: self.store) }
            guard let page = ui.page, let action = ui.computerDisconnectAction(from: page, in: self.store) else { return false }
            buttons.open(action, from: page, presenter: ui, in: self.store, editable: true)
            return buttons.model != nil
        }
        guard let removal = buttons.model else { throw Stop(text: "Remove this computer: the question did not open") }
        XCTAssertEqual(removal.chatCount, rows.count, "Remove this computer: the number of its chats")
        XCTAssertTrue(removal.contact(in: store) == .reached, "Remove this computer: the app says that the computer can't hear of it now")
        buttons.choose(.keep, on: removal, editable: true)
        guard case .confirming(let button) = removal.state else { throw Stop(text: "Remove this computer: the app does not ask again") }
        let work = Task { @MainActor in await buttons.confirm(button, on: removal, editable: true) }
        try await wait("the computer being removed", 60, { "removing: \(removal.state == .executing)" }) {
            if removal.state == .refused { throw Stop(text: "The computer being removed: the app refused it") }
            if removal.state == .unconfirmed { throw Stop(text: "The computer being removed: it was not finished") }
            return removal.state == .kept
        }
        await work.value
    }

    /// First and Work run in a Terminal, and Work is at work. The Mac app takes over: First runs in the app when this returns.
    private func moveWhileWorkIsBusy() async throws {
        try await pairAndCreateWork()
        try await talk(1, ["First", "Work"])
        store.send(Draft(text: Self.slow("Work")))
        try await wait("Work being at work", 60) { self.exists("asked-Work") }
        try await please("move-into-app", "the Mac app starting", 60)
        try await fact("first-moved", "First running under the Mac app", 240)
    }

    private func pairAndCreateWork() async throws {
        try await scan()
        try await list(["First bree"])
        try await create("Work", .ginger, opensChat: true)
        try await list(["First bree", "Work ginger"])
    }

    private func scan(_ name: String = "pairing-code", of main: String = "First") async throws {
        let file = try XCTUnwrap(Self.exchange).appendingPathComponent(name)
        let code = try String(contentsOf: file, encoding: .utf8)
        try await wait("the app opening", 30) { self.store.stateKnown && self.store.canOpenScanner }
        let scanner = PairingScanner()
        scanner.open(store)
        scanner.read(code, input: scanner.input, camera: true)
        guard let review = scanner.review else { throw Stop(text: "Scanning the code: the app refused it (\(Self.word(scanner.problem)))") }
        XCTAssertEqual(review.name, main, "The scanner: the name shown before Connect")
        scanner.connect(review.id)
        try await wait("Connect after scanning the code", 60, { "waiting: \(self.store.pairing != nil)" }) {
            if let problem = scanner.problem { throw Stop(text: "Connect after scanning the code: the app gave up (\(problem))") }
            scanner.reconcile()
            return scanner.ready != nil
        }
        guard let chat = scanner.ready, scanner.finish(chat) else { throw Stop(text: "Opening \(main)'s chat after pairing: it did not open") }
    }

    /// The computer's list holds exactly these, its main assistant on top, and that is still the same one.
    private func list(_ wanted: [String]) async throws {
        try await wait("the list showing " + wanted.joined(separator: ", "), Self.question, { self.shown }) {
            self.rows.map { "\($0.name) \($0.portrait?.rawValue ?? "without a picture")" }.sorted() == wanted.sorted() &&
                self.rows.first?.name == self.main && !self.rows.contains { [.failed, .unreachable, .disconnected].contains($0.state) }
        }
        if let before = mains[main] { XCTAssertEqual(rows.first?.id, before, "The list: \(main) became another assistant") }
        mains[main] = rows.first?.id
    }

    /// `losesTheReply`: the phone hears nothing from the tap on, and once the computer has saved the new assistant the
    /// connection is gone for a while.
    private func create(_ name: String, _ character: AssistantCharacter, opensChat: Bool = false, losesTheReply: Bool = false) async throws {
        let ui = ChatPresentation()
        try await wait("New assistant in the list", Self.question, { self.shown + "; " + self.whyNot }) {
            let panel = self.panel
            guard let section = self.computer(in: panel), let action = ui.drawerAction(section, in: self.store) else { return false }
            return ui.create(action, panel: panel, in: self.store)
        }
        guard let page = ui.page, case .creation(_, let form) = page.content else { throw Stop(text: "New assistant: the form did not open") }
        func look() throws {
            ui.reconcile(in: store)
            if ui.page == nil { throw Stop(text: "New assistant: the form closed by itself (\(form.state))") }
            if case .rejected(let code) = form.state { throw Stop(text: "Creating \(name): the computer refused it (\(code))") }
        }
        try await wait("Create in the form", Self.question, { "\(form.state); " + self.facts(form) }) {
            try look()
            self.note(self.facts(form))
            form.select(character)
            form.rename(name)
            guard form.button != nil else { return false }
            if losesTheReply, !self.exists("did-silence") { try await self.please("silence", "the phone no longer hearing the computer", 10) }
            guard let button = form.button else { return false }
            await form.apply(button)
            return form.hasRequest
        }
        if losesTheReply {
            try await please("cut-after-saving", "\(name) being saved on the computer", 60)
            try await wait("the app noticing that the connection is lost", 60, { "\(form.state); \(self.shown)" }) {
                try look()
                if form.state == .created { throw Stop(text: "Creating \(name): the reply arrived all the same, so this run shows nothing") }
                return self.store.current?.state == .connecting || self.store.current?.state.isOffline == true
            }
            try await please("line", "the connection being possible again", 10)
        }
        try await wait("the computer's confirmation of \(name)", Self.question, { "\(form.state)" }) {
            try look()
            return form.state == .created
        }
        guard let made = form.takeCompletion() else { throw Stop(text: "Creating \(name): the confirmation could not be used") }
        ui.created(made, from: page, in: store)
        ui.didDismiss(in: store)
        guard opensChat else { return }
        try await wait("\(name)'s chat opening by itself", Self.question, { self.shown + "; " + self.known(from: form.source.main) }) {
            await ui.advance(in: self.store)
            return ui.awaitingChat == nil
        }
        guard store.current?.name == name else { throw Stop(text: "\(name)'s chat: the app stayed in \(store.current?.name ?? "no chat")") }
        try await open(name)
    }

    /// Opens a chat from the list and waits until its assistant has answered this phone.
    private func open(_ name: String) async throws {
        try await wait("\(name)'s chat being connected", Self.question, { "\(self.shown); chat: \(Self.word(self.store.current?.state))" }) {
            guard let chat = self.rows.first(where: { $0.name == name })?.target else { return false }
            if self.store.target != chat { _ = self.store.selectChat(chat) }
            guard self.store.standsInChat(chat), let state = self.store.current?.state else { return false }
            return state == .idle || state.isWorking
        }
    }

    /// Asks in the open chat. The question is there once, or as often as it was asked, and so many answers in all.
    private func ask(_ question: String, answers: Int, times: Int = 1) async throws {
        store.send(Draft(text: question))
        try await answered(question, answers: answers, times: times)
    }

    private func answered(_ question: String, answers: Int, times: Int = 1) async throws {
        let name = store.current?.name ?? "no assistant"
        try await wait("\(name)'s answer to \"\(question)\"", 90, { "\(self.store.messages.count) messages in the chat" }) {
            count(.assistant, Self.answer) >= answers
        }
        XCTAssertEqual(count(.user, question), times, "\(name)'s chat: the question is there as often as it was asked")
        XCTAssertEqual(count(.assistant, Self.answer), answers, "\(name)'s chat: every answer is there once")
    }

    /// Chooses an OpenRouter model for the open chat as its AI page does it, with a look at the hosts first.
    private func chooseOnOpenRouter(model: String, effort: PickerEffort, host: PickerHost) async throws {
        var draft: AIChoiceDraft?
        try await wait("the hosts on the AI page", 15, { "\(self.ai), hosts \(Self.word(draft?.hosts).prefix(60))" }) {
            guard let anchor = AIChatAnchor(self.store), let context = AIChoiceContext.chat(anchor, in: self.store) else { return false }
            // The computer's list was read again meanwhile: the page starts over with the new one.
            if draft == nil || draft?.context != context {
                let page = AIChoiceDraft(context: context)
                page.visible = true
                page.selectProvider("openrouter")
                page.selectModel(model)
                guard page.isRouter, page.modelID == model else { throw Stop(text: "The AI page: OpenRouter or its model isn't offered") }
                draft = page
            }
            guard let page = draft else { return false }
            if let lookup = page.lookup { await page.ask(lookup, in: self.store) }
            page.observe(self.store.aiReport(for: context.source))
            switch page.hosts {
            case .ready: break
            case .failed, .stale:
                self.note("the hosts on the AI page: \(page.hosts), so the page starts again")
                draft = nil
                return false
            case .invalid: throw Stop(text: "The AI page: the model can't be used")
            case .none, .loading: return false
            }
            page.selectEffort(effort)
            page.selectHost(host)
            guard page.effort == effort, page.host == host else { throw Stop(text: "The AI page: the effort or the host isn't offered") }
            guard let choice = page.candidate(in: self.store) else { return false }
            await page.apply(choice, in: self.store)
            return true
        }
        if let refused = draft?.rejection { throw Stop(text: "The AI page: the app did not send the choice (\(refused))") }
    }

    /// The model and the effort under the field of the open chat, with the words the Mac's list uses too.
    private func shownAI(_ name: String) async throws -> String {
        var text = ""
        try await wait("\(name)'s AI in its chat", Self.question, { self.ai }) {
            guard self.store.current?.name == name, let entry = AIChoiceEntry(store: self.store), entry.context != nil,
                  let label = entry.label, let effort = label.effort else { return false }
            text = label.model + ", " + effort.rawValue
            return true
        }
        return text
    }

    /// A question in the open chat that the computer's AI answers only after `finish`: until then the assistant is at work.
    private func keepBusy(_ name: String) async throws {
        store.send(Draft(text: Self.slow(name)))
        try await wait("\(name)'s AI getting the slow question", 60, { self.shown }) { self.exists("asked-" + name) }
        try await shows(name, working: true)
    }

    /// A task has just begun or ended. The computer tells it by itself: the chat and the list show it within 3 seconds,
    /// and nobody asks. When it takes longer the run goes on, and the failure says how long it took.
    private func shows(_ name: String, working: Bool) async throws {
        let word = working ? "working" : "free", began = Date()
        func chat() -> AssistantState? { store.assistants.first { $0.name == name }?.state }
        try await wait("\(name) being shown as \(word)", 30, { "chat: \(Self.word(chat())), list: \(self.shown)" }) {
            guard let now = chat() else { return false }
            return (working ? now.isWorking : now == .idle) && self.state(of: name) == (working ? .working : .ready)
        }
        let seconds = Date().timeIntervalSince(began)
        note("\(name) is shown as \(word) after \(String(format: "%.1f", seconds)) seconds")
        XCTAssertLessThan(seconds, 3, "\(name) is shown as \(word) too late")
    }

    /// The computer's state for the open chat, asked anew as the Status page does it.
    private func readAgain() async throws -> RemoteView {
        let name = store.current?.name ?? "no assistant", began = Date().addingTimeInterval(-0.01)
        var view: RemoteView?
        try await wait("\(name)'s state, asked anew", Self.question, { "asked \(self.store.remote?.stateAskedAt != nil), \(self.shown)" }) {
            guard let remote = self.store.remote, let asked = remote.stateAskedAt, asked >= began else {
                if self.store.remote?.reading != true { self.store.refreshRemote() }
                return false
            }
            view = remote
            return true
        }
        return try XCTUnwrap(view)
    }

    /// Lets the AI answer that question. `name`'s chat is open; so many answers are in it afterwards.
    private func finish(_ name: String, answers: Int) async throws {
        try leave("please-answer-" + name)
        try await wait("\(name)'s answer to the slow question", 90, { "\(self.shown); \(self.store.messages.count) messages in the chat" }) {
            self.count(.assistant, Self.answer) >= answers
        }
        try await shows(name, working: false)
        XCTAssertEqual(count(.user, Self.slow(name)), 1, "\(name)'s chat: the slow question is there once")
        XCTAssertEqual(count(.assistant, Self.answer), answers, "\(name)'s chat: every answer is there once")
    }

    private nonisolated static func slow(_ name: String) -> String { "Take your time, \(name)." }

    private func count(_ sender: Sender, _ text: String) -> Int { store.messages.filter { $0.sender == sender && $0.text == text }.count }

    /// Asks the script for something that only the computer's side can do, and waits until it is done.
    private func please(_ what: String, _ step: String, _ seconds: Double) async throws {
        try leave("please-" + what)
        try await wait(step, seconds) { self.exists("did-" + what) }
    }

    private func leave(_ file: String) throws { try Data().write(to: XCTUnwrap(Self.exchange).appendingPathComponent(file)) }

    private func exists(_ file: String) -> Bool {
        Self.exchange.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent(file).path) } ?? false
    }

    /// The script on the computer stops and starts Briglia when it finds this file, and leaves another one when it runs.
    private func restartComputer() async throws {
        try leave("restart")
        try await wait("Briglia being started again on the computer", 210) { self.exists("restarted") }
    }

    /// Deletes the added assistant whose chat is open, usually Work, from its settings page. `refused`: the answer the computer
    /// has to give instead. `others`: how many stay in the list.
    private func delete(refused: AssistantOperationResult.Code? = nil, others: Int = 1) async throws {
        let page = try await confirmDeletion()
        // Work's own chat ends with it, so the page need not live to see the confirmation.
        try await wait(refused == nil ? "Work leaving the list" : "the computer saying that it can't delete Work", 120, { "\(page.state); \(self.shown)" }) {
            page.reconcile()
            if case .rejected(let code) = page.state {
                guard code == refused else { throw Stop(text: "Deleting Work: the computer refused it (\(code))") }
                return true
            }
            if refused != nil, self.rows.count == others { throw Stop(text: "Deleting Work: it is gone although it could not be stopped") }
            return self.rows.count == others
        }
    }

    /// Deleted on this iPhone, an assistant takes its chat with it.
    private func chatIsGone(_ id: String) async throws {
        try await wait("Work's chat leaving this iPhone", 30, { self.chats }) { !self.store.assistants.contains { $0.id == id } }
    }

    /// All the buttons of Work's settings page up to the last one of the deletion, each of them once. The system's
    /// question makes the app inactive. After the answer the app does what it does whenever it is active again, and
    /// nothing of that may take the confirmation away in the seconds until the last button is pressed.
    ///
    /// Only another list may: the computer numbers it anew a moment after Work was connected for the first time. The page
    /// then says that something changed, and like a person the test starts again, at most twice.
    private func confirmDeletion() async throws -> AssistantSettingsModel {
        let page = try await settings()
        var tries = 0
        while true {
            tries += 1
            try await wait("Delete on Work's settings page", Self.question, { "\(page.state)" }) {
                page.reconcile()
                guard let button = page.reviewButton else { return false }
                page.reviewDeletion(button)
                return true
            }
            guard let question = page.verificationButton else { throw Stop(text: "Deleting Work: the question can't be answered (\(page.state))") }
            let list = page.scope.directory.revision
            page.authenticate(question)
            page.activityChanged(active: false, background: false)
            owner.agree()
            BrigliaApp.installation.0.foreground()
            page.activityChanged(active: true, background: false)
            var last: AssistantSettingsModel.Button?
            for turn in 0...30 {
                page.reconcile()
                last = page.state == .confirmed ? page.applyButton : nil
                guard last != nil, turn < 30 else { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            if let last {
                await page.apply(last)
                if page.hasRequest {
                    note("the last button was sent at try \(tries), list \(page.scope.directory.revision)")
                    return page
                }
            }
            let now = page.scope.directory.revision
            let said = page.outdated && (page.state == .editing || page.paused)
            let what = "list \(list) at the system's question, \(now) now, the page \(said ? "says" : "doesn't say") that something changed"
            note("the confirmation was lost at try \(tries): " + what)
            guard said, now != list, tries < 3 else {
                throw Stop(text: "Deleting Work: the confirmation was lost after the system's question (\(page.state), \(what), try \(tries))")
            }
        }
    }

    /// First is running again, and nobody touches the iPhone: the list shows what the computer has saved, and the change is
    /// no longer waiting for its result.
    private func settled(_ what: String, _ expected: [String], _ page: AssistantSettingsModel) async throws {
        try await wait("the iPhone finding out by itself about " + what, 180, {
            "\(self.shown); " + (self.store.pairedComputers.first.map { self.known(from: $0.main) } ?? "no computer")
        }) {
            page.reconcile()
            guard let main = self.store.pairedComputers.first?.main, let report = self.store.aiReport(for: main) else { return false }
            self.note(self.known(from: main))
            return report.pending == nil && self.rows.map { "\($0.name) \($0.portrait?.rawValue ?? "?")" }.sorted() == expected.sorted()
        }
        note("nothing is waiting any more, the settings page says: \(page.state)")
        if case .rejected(let code) = page.state { XCTFail("The settings page: it says that \(what) was refused (\(code)), but the computer has saved it") }
    }

    /// What this phone keeps of an assistant it is no longer connected to: a chat that says so and can only be read. The run
    /// goes on when it is wrong, and its failure is told apart from the list's.
    private func keptChat(of assistant: Assistant, _ messages: [String]) async {
        let id = assistant.id
        func wrong(_ what: String) { XCTFail("The list is ok, \(assistant.name)'s chat is not: \(what)") }
        func state() -> String { store.assistants.first { $0.id == id }.map { "\($0.state)" } ?? "there is no chat" }
        var kept: AssistantPanel.Row?
        do {
            try await wait("\(assistant.name)'s chat saying that it is no longer connected", 10, { state() }) {
                kept = self.panel.sections.first { $0.id == .disconnected }?.rows.first { $0.target?.assistant == id }
                return kept != nil
            }
        } catch {
            return wrong("after 10 seconds it says: \(state())")
        }
        guard let row = kept, let chat = panel.selection(for: row), store.selectChat(chat) else { return wrong("it can't be opened") }
        do {
            try await wait("\(assistant.name)'s old messages", 10) { Array(self.store.messages.map(\.text).prefix(messages.count)) == messages }
        } catch {
            wrong("the old messages are not all there, \(store.messages.count) of \(messages.count)")
        }
        if store.send(Draft(text: "Still there?"), to: store.target) || count(.user, "Still there?") > 0 { wrong("it still takes a message") }

        let own = FileManager.default.temporaryDirectory.appendingPathComponent("joint-sharing-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: own) }
        let root = SharedStaging.root() ?? own
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            var offered: [String] = []
            try await wait("the chats offered for sharing", 30) {
                guard ShareIntake.publishTargets(store: self.store, root: root) else { return false }
                offered = SharedStaging.readTargets(root: root)?.targets.map(\.assistant) ?? []
                return !offered.isEmpty
            }
            if offered.contains(id) { wrong("it is still offered for sharing") }
        } catch {
            wrong("sharing offers no chat at all any more")
        }
    }

    /// The last four characters of the OpenRouter key, as the open chat's key page shows them. The computer is asked anew.
    private func savedKey() async throws -> String {
        let remote = try await readAgain()
        guard let key = remote.entry("openrouter")?.keyLastFour else {
            throw Stop(text: "The saved key: the computer shows none (\(remote.providerEntries.count) providers)")
        }
        return key
    }

    /// "Check and replace" on the page of the OpenRouter key.
    private func replaceKey(with key: String) async throws {
        let before = try await readAgain()
        guard let revision = before.entry("openrouter")?.revision else { throw Stop(text: "Replacing the key: the page offers no replacement") }
        let ask = ProviderAsk(kind: .keyReplace(provider: "openrouter", model: nil, revision: revision))
        guard let press = store.provider(ask, secret: key, for: store.target) else { throw Stop(text: "Replacing the key: the app did not send it") }
        func outcome() -> RemoteView.Press.Outcome? { store.remote?.presses.first { $0.id == press }?.outcome }
        try await wait("the computer's answer about the new key", 90, { Self.word(outcome()) }) {
            switch outcome() {
            case .done?: return true
            case nil, .waiting?: return false
            case let other?: throw Stop(text: "Replacing the key: it was not saved (\(other))")
            }
        }
    }

    /// The settings page of the assistant whose chat is open.
    private func settings() async throws -> AssistantSettingsModel {
        let flow = AssistantSettingsFlow(store: store) { [owner] in owner }
        var page: AssistantSettingsModel?
        try await wait("Work's settings page", Self.question, { self.shown }) {
            page = AssistantSettingsScope(from: ChatOrigin(self.store), in: self.store).flatMap { flow.prepare($0) }
            return page != nil
        }
        return try XCTUnwrap(page)
    }

    /// Why the form can or can't be used, without names, keys or ids.
    private func facts(_ form: NewAssistantModel) -> String {
        let report = store.aiReport(for: form.source.main)
        let list = report?.directory
        let same = report?.picker.map { $0.json == form.context?.snapshot.json }
        return ["form \(form.state)", "form list \(form.source.revision)", "form AI \(form.context != nil)",
                "report \(report != nil)", "as in the router \(form.flow.link.assistantOperations(for: form.source.main.assistant)?.displayed == report)",
                "access \(report?.access != nil)", "same access \(report?.access == form.context?.access)",
                "list \(list.map { "\($0.revision)" } ?? "none")", "reason \(list?.reason?.rawValue ?? "none")",
                "states \(list?.entries.map { "\($0.state)" }.joined(separator: "/") ?? "none")",
                "AI \(same.map { $0 ? "same" : "other" } ?? "none")", "refreshing \(report?.refreshing == true)",
                "pending \(report?.pending != nil)", "deferred \(report?.deferred != nil)", "enrolling \(report?.enrolling != nil)",
                "same chat \(store.captureChat(form.source.main.assistant) == form.source.main)", "chat open \(AIChatAnchor(store) != nil)",
        ].joined(separator: ", ")
    }

    /// What the phone knows of the computer over the first assistant's connection, without names, keys or ids.
    private func known(from main: AssistantTarget) -> String {
        guard let report = store.aiReport(for: main) else { return "no report" }
        let rows = report.directory?.entries.map { "\($0.state)\($0.identity.key == nil ? " without a key" : "")" }
        return ["list \(report.directory.map { "\($0.revision)" } ?? "none")", "rows \(rows?.joined(separator: "/") ?? "none")",
                "reason \(report.directory?.reason?.rawValue ?? "none")", "AI \(report.picker != nil)",
                "refreshing \(report.refreshing)", "pending \(report.pending != nil)", "enrolling \(report.enrolling != nil)",
                "receipt \(report.receipt?.code.rawValue ?? "none")", "enrolled \(report.enrollmentResult?.code.rawValue ?? "none")",
                "chats \(store.assistants.map { "\($0.state)" }.joined(separator: "/"))",
                "shown \(rowsShown)",
        ].joined(separator: ", ")
    }

    private var knownNow: String? {
        (computer(in: panel)?.rows.first?.target ?? store.pairedComputers.first?.main).map { known(from: $0) }
    }

    /// For a New assistant that can't be tapped: whether the list would allow it, and what the phone knows.
    private var whyNot: String {
        "allowed by the list \(computer(in: panel)?.creation != nil), " + (knownNow ?? "no computer in the list")
    }

    private var rowsShown: String { self.rows.isEmpty ? "none" : self.rows.map { "\($0.state)" }.joined(separator: "/") }

    private var noted = ""
    private func note(_ text: String) {
        guard text != noted else { return }
        noted = text
        FileHandle.standardError.write(Data("Joint fact: \(Date().formatted(.iso8601.time(includingFractionalSeconds: true))) \(text)\n".utf8))
    }

    // MARK: what a person sees

    private var panel: AssistantPanel {
        AssistantPanel(assistants: store.assistants, selected: store.target, computers: store.pairedComputers)
    }

    private func computer(in panel: AssistantPanel) -> AssistantPanel.Section? {
        let computers = panel.sections.filter { if case .computer = $0.id { return true } else { return false } }
        if let place { return computers.first { $0.id == place } }
        return computers.count == 1 ? computers[0] : nil
    }

    private var rows: [AssistantPanel.Row] { computer(in: panel)?.rows ?? [] }
    private var shown: String { rows.isEmpty ? "no list" : rows.map { "\($0.name) \($0.state)" }.joined(separator: ", ") }

    private var ai: String {
        guard let entry = AIChoiceEntry(store: store) else { return "no AI shown" }
        return "effort \(entry.context?.active?.effort.rawValue ?? "not known"), \(Self.word(entry.status))"
    }

    private static func word<T>(_ value: T?) -> String { value.map { "\($0)" } ?? "none" }

    // MARK: running

    /// For the steps that need an answer to one of the app's own questions. The app gives such a question up after 45
    /// seconds and starts again without a word: a step that may take longer than that would hide it.
    private nonisolated static let question = 40.0

    private func wait(_ step: String, _ seconds: Double, _ now: () -> String = { "" }, until done: () async throws -> Bool) async throws {
        FileHandle.standardError.write(Data("Joint step: \(step)\n".utf8))
        note("the step begins: " + step)
        let end = Date().addingTimeInterval(seconds)
        while try await !done() {
            if let known = knownNow { note(known) }
            guard Date() < end else {
                let state = now()
                throw Stop(text: "\(step): not after \(Int(seconds)) seconds" + (state.isEmpty ? "" : " (\(state))"))
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func joint(_ steps: () async throws -> Void) async {
        do {
            try await steps()
        } catch {
            picture()
            XCTFail((error as? Stop)?.text ?? "The test itself: \(error)")
        }
    }

    /// What the app showed when it went wrong, beside the pairing code in the lab that is kept.
    private func picture() {
        let windows = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }
        guard let window = windows.first, let folder = Self.exchange else { return }
        let image = UIGraphicsImageRenderer(bounds: window.bounds).pngData { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
        try? image.write(to: folder.appendingPathComponent("phone.png"))
    }
}
