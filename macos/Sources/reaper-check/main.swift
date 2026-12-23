import Foundation
import ReaperCore
import ReaperMLX

let args = CommandLine.arguments
switch args.dropFirst().first {
case "local":
    // reaper-check local [model]: loads the on-device model and asks it two questions
    let id = args.count > 2 ? args[2] : LocalModel.choices[0].id
    let model = LocalModel()
    for body in [
        "Subject: 50% OFF everything ends tonight! Shop now. Unsubscribe.",
        "Subject: Your lease agreement, signed copy attached. Please keep for your records.",
    ] {
        let start = Date()
        let v = try await model.classify(
            [
                ChatMessage(role: "system", content: "You help someone clear out an old mailbox."),
                ChatMessage(
                    role: "user",
                    content: "\(body)\n\nShould this email be deleted today? Answer with one word, Yes to delete it or No to keep it."),
            ], model: id)
        print(v.delete == true ? "delete" : "keep", v.confidence, String(format: "%.2fs", Date().timeIntervalSince(start)))
    }
case "parity":
    try Check.run(input: URL(filePath: args[2]), account: args[3])
case "labels":
    // Scores a model against hand labels, alone and with similarity. The scores
    // file saves its answers; a date tests only emails labelled since then
    try await Check.labels(
        account: args[2], model: args.count > 3 ? args[3] : LocalModel.choices[0].id, LocalModel(),
        scores: args.count > 4 ? URL(filePath: args[4]) : nil,
        since: args.count > 5 ? try Date(args[5], strategy: .iso8601) : nil)
default:
    print("usage: reaper-check local [model] | labels <account folder> [model] [scores.json] [since] | parity <file.jsonl> <account folder>")
}
