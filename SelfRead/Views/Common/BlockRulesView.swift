import SwiftUI

/// 屏蔽词管理
struct BlockRulesView: View {
    @Environment(ReaderSettings.self) private var settings
    @State private var editing: BlockRule?

    var body: some View {
        List {
            Section {
                ForEach(settings.blockRules) { rule in
                    Button { editing = rule } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(rule.text).lineLimit(2).foregroundStyle(.primary)
                            Text(rule.wholeParagraph ? "删掉整段" : "只删这几个字").font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .onDelete { settings.blockRules.remove(atOffsets: $0) }
            } footer: {
                if !settings.blockRules.isEmpty {
                    Text("对所有书生效，不分简繁。只影响显示，删掉屏蔽词后原文会恢复。")
                }
            }
        }
        .overlay {
            if settings.blockRules.isEmpty {
                ContentUnavailableView("还没有屏蔽词", systemImage: "nosign",
                                       description: Text("上下滚动模式下长按一段正文即可添加，也可以点右上角手动添加。"))
            }
        }
        .navigationTitle("屏蔽词")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { editing = BlockRule(text: "", wholeParagraph: false) } label: { Image(systemName: "plus") }
                    .accessibilityLabel("添加屏蔽词")
            }
        }
        .sheet(item: $editing) { BlockRuleEditor(rule: $0) }
    }
}

/// 添加或修改一条屏蔽词；传入本章段落时显示会影响多少段
struct BlockRuleEditor: View {
    @Environment(ReaderSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State var rule: BlockRule
    var paragraphs: [String] = []

    private var text: String { BlockRule.normalized(rule.text) }
    private var isValid: Bool { text.count >= BlockRule.minimumLength }

    private var affected: Int {
        guard isValid else { return 0 }
        let filter = ParagraphFilter(rules: [rule])
        return paragraphs.count { filter.matches($0) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("要屏蔽的文字", text: $rule.text, axis: .vertical).lineLimit(2...8)
                    Picker("处理方式", selection: $rule.wholeParagraph) {
                        Text("只删这几个字").tag(false)
                        Text("删掉整段").tag(true)
                    }
                    .pickerStyle(.segmented)
                } footer: {
                    if !text.isEmpty && !isValid {
                        Text("至少 \(BlockRule.minimumLength) 个字，太短会误删正文。")
                    } else if isValid && !paragraphs.isEmpty {
                        Text("本章有 \(affected) 段会受影响。只留下广告里固定不变的几个字，效果最好。")
                    }
                }
            }
            .navigationTitle("屏蔽这类内容")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        rule.text = text
                        settings.saveBlockRule(rule)
                        dismiss()
                    }
                    .disabled(!isValid)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
