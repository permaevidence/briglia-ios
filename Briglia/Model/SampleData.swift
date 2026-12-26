import Foundation

/// The demo conversation and settings lists. Invented content only.
enum SampleData {
    static var bree: Assistant {
        Assistant(id: "bree", name: "Bree", computer: "Mac mini", version: "0.2.71", state: .idle,
                  unread: 0, preview: "", accent: .chestnut)
    }

    static var health: Assistant {
        Assistant(id: "health", name: "Health", computer: "Mac mini", version: "0.2.71", state: .idle,
                  unread: 1, preview: L("Your vitamin D result is back: 34 ng/mL, in range."), accent: .sage)
    }

    /// Two more, for a computer with four (`-demoAssistants 4`).
    static var more: [Assistant] {
        ["Work", "Studio"].map {
            Assistant(id: $0.lowercased(), name: $0, computer: "Mac mini", version: "0.2.71", state: .idle,
                      unread: 0, preview: "", accent: .chestnut)
        }
    }

    private static func today(_ hour: Int, _ minute: Int) -> Date {
        Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: Date()) ?? Date()
    }

    static func conversation(finished: Bool) -> [ChatMessage] {
        var thread: [ChatMessage] = [
            ChatMessage(.user, at: today(9, 12), L("Morning Bree. Did the backup finish last night?")),
            ChatMessage(.assistant, at: today(9, 12), L("sample.backup")),
            ChatMessage(.assistant, at: today(10, 0), L("sample.reminder"), origin: .reminder),
            ChatMessage(.user, at: today(11, 40),
                        voice: VoiceNote(seconds: 14, transcript: L("Can you check why the website build failed, and fix it if it's something small?"))),
            ChatMessage(.assistant, at: today(11, 43),
                        L("sample.build.before") + "\n\n```\n- \"sharp\": \"^0.36.2\"\n+ \"sharp\": \"^0.36.4\"\n```\n\n" + L("sample.build.after"),
                        choices: [Choice(title: L("Deploy"), isPrimary: true), Choice(title: L("Not now"))]),
            ChatMessage(.user, at: today(11, 51), L("What does this letter want from me?"),
                        attachments: [Attachment(kind: .photo(.letter))]),
            ChatMessage(.assistant, at: today(11, 52), L("sample.letter"),
                        attachments: [Attachment(kind: .document(name: L("Meter reading form.pdf"), detail: "PDF · 214 KB"))]),
            ChatMessage(.user, at: today(12, 5),
                        L("Compare the three solar inverter quotes in my Documents folder and tell me which one is best.")),
        ]
        if finished {
            thread.append(ChatMessage(.assistant, at: today(12, 9), L("sample.quotes"),
                                      attachments: [Attachment(kind: .photo(.chart))]))
        }
        return thread
    }

    static var healthConversation: [ChatMessage] {
        [ChatMessage(.assistant, at: today(8, 30), L("Your vitamin D result is back: 34 ng/mL, in range."), origin: .watcher)]
    }

    static func status(working: Bool) -> StatusSnapshot {
        var status = StatusSnapshot()
        status.memoryUsed = 154
        status.spendToday = 0.42
        status.spendMonth = 7.10
        status.updateAvailable = "0.2.72"
        status.relaysOnline = 3
        if working {
            status.steps = [
                StatusStep(time: "12:05", label: L("Looked in Documents/Quotes")),
                StatusStep(time: "12:05", label: L("Read Quote-SunTech.pdf")),
                StatusStep(time: "12:06", label: L("Read Quote-Fronius.pdf")),
                StatusStep(time: "12:06", label: L("Reading Quote-Huawei.pdf"), isCurrent: true),
            ]
            status.jobs = [
                BackgroundJob(title: L("Checking the website build"), kind: L("Command"), running: L("12 min")),
                BackgroundJob(title: L("Inverter reliability research"), kind: L("Web researcher"), running: L("3 min")),
            ]
        } else {
            status.steps = [
                StatusStep(time: "12:05", label: L("Looked in Documents/Quotes")),
                StatusStep(time: "12:06", label: L("Read three quotes")),
                StatusStep(time: "12:08", label: L("Made the comparison chart")),
            ]
        }
        return status
    }

    static func name(of kind: ProviderKind) -> String {
        switch kind {
        case .openRouter: return "OpenRouter"
        case .chatGPT: return "ChatGPT"
        case .openCode: return "OpenCode Go"
        case .openAI: return "OpenAI"
        case .server: return L("Your own server")
        }
    }

    static var providers: [ProviderOption] {
        [ProviderOption(id: "openRouter", kind: .openRouter, name: "OpenRouter", detail: String(format: L("Key ending in %@"), "4f2a")),
         ProviderOption(id: "chatgpt", kind: .chatGPT, name: "ChatGPT", detail: L("Signed in · Plus plan"))]
    }

    static func models(of kind: ProviderKind) -> [ModelOption] {
        switch kind {
        case .openRouter, .openCode:
            return [ModelOption(id: "deepseek-v4.1-flash", name: "DeepSeek V4.1 Flash", note: L("Fast and inexpensive")),
                    ModelOption(id: "gpt-6-sol", name: "GPT-6 Sol", note: L("Most capable")),
                    ModelOption(id: "gpt-6-luna", name: "GPT-6 Luna", note: L("Quick, good with images")),
                    ModelOption(id: "kimi-k3", name: "Kimi K3", note: L("Strong at long tasks")),
                    ModelOption(id: "glm-5.3", name: "GLM 5.3", note: L("Balanced"))]
        case .chatGPT, .openAI:
            return [ModelOption(id: "gpt-6.1-sol", name: "GPT-6.1 Sol", note: L("Most capable")),
                    ModelOption(id: "gpt-6-luna", name: "GPT-6 Luna", note: L("Quick, good with images")),
                    ModelOption(id: "gpt-6-astra", name: "GPT-6 Astra", note: L("For the hardest problems"))]
        case .server:
            return [ModelOption(id: "qwen3-coder", name: "qwen3-coder:30b", note: L("Listed by your server")),
                    ModelOption(id: "llama4", name: "llama4:70b", note: L("Listed by your server"))]
        }
    }

    static var relays: [Relay] {
        [Relay(id: "1", host: "relay.primal.net", online: true, latencyMs: 142),
         Relay(id: "2", host: "relay.snort.social", online: true, latencyMs: 210),
         Relay(id: "3", host: "relay.oxtr.dev", online: true, latencyMs: 188),
         Relay(id: "4", host: "relay.ditto.pub", online: false, latencyMs: 0)]
    }
}
