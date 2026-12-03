import ElementaryUI
import JavaScriptEventLoop

@main
struct LazyDemo {
    static func main() {
        // Lets Swift concurrency run on the browser's event loop: module downloads are awaited.
        JavaScriptEventLoop.installGlobalExecutor()
        Application(AppView()).mount(in: "#app")
    }
}
