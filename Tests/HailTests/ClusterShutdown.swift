import Dispatch
import DistributedCluster

extension ClusterSystem {
    /// Shuts it down on a thread of its own. Shutting down blocks the thread it's called on until
    /// the system's plugins have stopped, and stopping them takes a task: called from tests' own
    /// tasks, enough of them at once leave no thread to run it, and every test waits for ever.
    func shutDownOffTasks() {
        DispatchQueue.global().async { self.shutDownOffTasks() }
    }
}
