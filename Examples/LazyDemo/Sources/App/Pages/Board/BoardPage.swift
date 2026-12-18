import ElementaryUI
import WasmSplit

// The board page (split module `BoardPage`): a kanban board with editing, filters, search and animated moves.

@WasmSplit(as: AnyView.self)
@View
struct BoardPage {
    @State var tasks: [BoardTask]

    init() {
        tasks = BoardTask.samples()
    }
    @State var query = ""
    @State var tagFilter = 0
    @State var starredOnly = false
    @State var newTitle = ""
    @State var newPriority = 1
    @State var newTag = 0
    @State var editing: Int? = nil
    @State var editTitle = ""

    var nextID: Int { (tasks.map { $0.id }.max() ?? 0) + 1 }

    func visible(_ task: BoardTask) -> Bool {
        (tagFilter == 0 || task.tag == BoardTask.tags[tagFilter - 1]) && (!starredOnly || task.starred)
            && (matches(task.title, query) || matches(task.tag, query))
    }

    func update(_ id: Int, _ change: (inout BoardTask) -> Void) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        change(&tasks[index])
    }

    func add() {
        let title = Markdown.trim(newTitle)
        guard !title.isEmpty else { return }
        withAnimation(.bouncy) {
            tasks.append(
                BoardTask(
                    id: nextID,
                    title: title,
                    tag: BoardTask.tags[newTag],
                    stage: .backlog,
                    priority: Priority(rawValue: newPriority)!,
                    estimate: 2
                )
            )
        }
        newTitle = ""
    }

    func move(_ id: Int, by delta: Int) {
        withAnimation(.smooth) {
            update(id) { task in
                task.stage = Stage(rawValue: min(max(task.stage.rawValue + delta, 0), Stage.allCases.count - 1))!
            }
        }
    }

    var body: some View {
        let shown = tasks.filter(visible)
        let done = tasks.filter { $0.stage == .done }
        let points = tasks.reduce(0) { $0 + $1.estimate }
        let donePoints = done.reduce(0) { $0 + $1.estimate }

        PageHeader(title: "Board", subtitle: "Tasks are plain Swift values; moves animate with ElementaryUI's FLIP layout.")
        div(.class("stats")) {
            StatCard(label: "Tasks", value: Format.grouped(tasks.count), detail: "\(shown.count) shown")
            StatCard(label: "Done", value: Format.percent(tasks.isEmpty ? 0 : Double(done.count) / Double(tasks.count)))
            StatCard(label: "Points left", value: Format.grouped(points - donePoints), detail: "of \(points)")
            StatCard(label: "Starred", value: Format.grouped(tasks.filter { $0.starred }.count))
        }
        div(.class("filters")) {
            SearchField(text: $query, placeholder: "Search tasks")
            Segmented(options: ["All tags"] + BoardTask.tags, selection: $tagFilter)
            label(.class("check")) {
                input(.type(.checkbox)).bindChecked($starredOnly)
                "Starred only"
            }
        }
        div(.class("panel add-task")) {
            input(.type(.text), .placeholder("New task, then Enter"))
                .bindValue($newTitle)
                .onKeyDown { event in if event.key == "Enter" { add() } }
            Segmented(options: Priority.allCases.map { $0.title }, selection: $newPriority)
            Segmented(options: BoardTask.tags, selection: $newTag)
            button(.class("primary")) { "Add" }.onClick { _ in add() }
        }
        div(.class("board")) {
            ForEach(Stage.allCases, id: { $0 }) { stage in
                let column = shown.filter { $0.stage == stage }
                section(.class("column")) {
                    div(.class("column-head")) {
                        h3 { stage.title }
                        Badge(text: "\(column.count)")
                        span(.class("muted")) { "\(column.reduce(0) { $0 + $1.estimate }) pts" }
                    }
                    div(.class("cards-col")) {
                        ForEach(column, id: { $0.id }) { task in
                            TaskCard(
                                task: task,
                                isEditing: editing == task.id,
                                editTitle: $editTitle,
                                onMove: { delta in move(task.id, by: delta) },
                                onStar: { update(task.id) { $0.starred.toggle() } },
                                onEdit: {
                                    editing = task.id
                                    editTitle = task.title
                                },
                                onSave: {
                                    let title = Markdown.trim(editTitle)
                                    if !title.isEmpty { update(task.id) { $0.title = title } }
                                    editing = nil
                                },
                                onDelete: {
                                    withAnimation(.smooth) { tasks.removeAll { $0.id == task.id } }
                                }
                            )
                            .transition(.fade)
                        }
                        if column.isEmpty { p(.class("empty")) { "Nothing here" } }
                    }
                    .animateContainerLayout()
                }
            }
        }
    }
}

@View
struct TaskCard {
    var task: BoardTask
    var isEditing: Bool
    var editTitle: Binding<String>
    var onMove: (Int) -> Void
    var onStar: () -> Void
    var onEdit: () -> Void
    var onSave: () -> Void
    var onDelete: () -> Void

    var body: some View {
        article(.class(task.starred ? "task starred" : "task")) {
            if isEditing {
                input(.type(.text)).bindValue(editTitle)
                    .onKeyDown { event in if event.key == "Enter" { onSave() } }
                div(.class("task-actions")) {
                    button(.class("primary")) { "Save" }.onClick { _ in onSave() }
                }
            } else {
                div(.class("task-title")) {
                    button(.class("star"), .title("Star")) { task.starred ? "★" : "☆" }.onClick { _ in onStar() }
                    span { task.title }
                }
                div(.class("task-meta")) {
                    Badge(text: task.tag)
                    Badge(text: task.priority.title, tone: task.priority.tone)
                    span(.class("muted")) { "#\(task.id) · \(task.estimate) pts" }
                }
                div(.class("task-actions")) {
                    button(.title("Move left")) { "←" }.onClick { _ in onMove(-1) }
                    button(.title("Move right")) { "→" }.onClick { _ in onMove(1) }
                    button { "Edit" }.onClick { _ in onEdit() }
                    button(.class("danger")) { "Delete" }.onClick { _ in onDelete() }
                }
            }
        }
    }
}
