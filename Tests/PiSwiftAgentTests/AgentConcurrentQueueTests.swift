import PiSwiftAI
@testable import PiSwiftAgent
import Testing

private func queueMessage(_ id: Int) -> AgentMessage {
    .user(UserMessage(content: .text("queued"), timestamp: Int64(id)))
}

@Test(arguments: [false, true], [false, true])
func concurrentQueueOperationsKeepEveryMessage(followUp: Bool, oneAtATime: Bool) async {
    let agent = Agent(AgentOptions(
        steeringMode: oneAtATime ? .oneAtATime : .all,
        followUpMode: oneAtATime ? .oneAtATime : .all
    ))
    let append = followUp ? agent.followUp : agent.steer
    let dequeue = followUp ? agent.dequeueFollowUpMessages : agent.dequeueSteeringMessages
    let appendToOtherQueue = followUp ? agent.steer : agent.followUp
    let clearOtherQueue = followUp ? agent.clearSteeringQueue : agent.clearFollowUpQueue

    // Only clear the other queue. This gives an exact count for each removal.
    let clearCount = 32
    for id in 1...clearCount {
        appendToOtherQueue(queueMessage(-id))
    }
    let workerCount = 8
    let batchSize = 64
    let delivered = await withTaskGroup(of: [Int64].self) { group in
        for worker in 0..<workerCount {
            group.addTask {
                var ids = [Int64]()
                for offset in 0..<batchSize {
                    append(queueMessage(worker * batchSize + offset))
                    if offset.isMultiple(of: 2) {
                        let batch = dequeue()
                        if oneAtATime {
                            #expect(batch.count <= 1)
                        }
                        ids.append(contentsOf: batch.map(\.timestamp))
                    }
                }
                return ids
            }
        }
        group.addTask {
            for _ in 0..<batchSize {
                clearOtherQueue()
                await Task.yield()
            }
            return []
        }
        var ids = [Int64]()
        for await result in group { ids.append(contentsOf: result) }
        return ids
    }

    agent.steeringMode = .all
    agent.followUpMode = .all
    let remaining = agent.peekQueuedMessages().map(\.timestamp)
    let appendCount = workerCount * batchSize + clearCount
    let removalCount = delivered.count + clearCount
    #expect(appendCount - removalCount == remaining.count)
    let expected = (0..<(workerCount * batchSize)).map { Int64($0) }
    #expect((delivered + remaining).sorted() == expected)
    #expect(dequeue().map(\.timestamp) == remaining)
    #expect(!agent.hasQueuedMessages())
}

@Test func concurrentClearAllQueuesPreservesPairOrder() async {
    let agent = Agent(AgentOptions(steeringMode: .all, followUpMode: .all))
    for _ in 0..<32 {
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for id in 0..<64 {
                    let message = queueMessage(id)
                    agent.steer(message)
                    agent.followUp(message)
                }
            }
            group.addTask {
                for _ in 0..<32 { agent.clearAllQueues() }
            }
            group.addTask {
                for _ in 0..<32 {
                    _ = agent.dequeueFollowUpMessages()
                    _ = agent.dequeueSteeringMessages()
                }
            }
        }
        let steering = agent.dequeueSteeringMessages().map(\.timestamp)
        let followUps = agent.dequeueFollowUpMessages().map(\.timestamp)
        // Each steering append precedes its follow-up. Each follow-up removal
        // precedes the steering removal, or both occur in one clear operation.
        #expect(steering == Array(followUps.suffix(steering.count)))
    }
}
