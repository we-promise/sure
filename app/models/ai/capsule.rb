# Where AI calls may run: inside a job on one of the AI queues, which only the worker's AI
# capsules poll, so no model call holds a Puma thread or skips the queue that puts chat first.
#
# ApplicationJob marks a job as inside when its queue is an AI queue, and as on the wrong queue
# otherwise. The mark is fiber storage, like Ai::CallContext and the lane (Ai::Sequencer), so
# threads the job starts (Jev's parallel requests) inherit it. That cuts both ways: a thread
# started inside a job stays inside after the job ends, and a pool thread created outside a job
# is outside when a job uses it. Jev's pool is built per call, so nothing breaks today; whoever
# adds a shared pool must carry the mark and the lane across by hand.
#
# `check!` is for the transports: in development and test it raises when a call is made anywhere
# else. `check_job!` is its half for jobs: every transport call runs it, so a job on any other
# queue that calls a model raises in development and test. Production only logs, on purpose:
# a call that slipped through is slower, not wrong, and `check_job!` logs it while the call runs
# in the prompt lane (ApplicationJob). Evals and the console opt out with `outside { }`.
module Ai::Capsule
  # A bug, not a model failure, so it isn't an Ai::Error that the plumbing rescues.
  class Violation < StandardError; end

  module_function

  def inside? = Fiber[:ai_capsule] == :inside

  # Marks the block as inside when `queue` is an AI queue, and as on the wrong queue otherwise.
  def within(queue, &block)
    mark(Ai::Routes.ai_queues.include?(queue.to_s) ? :inside : :wrong_queue, &block)
  end

  # Passes `check!` without being inside, for code that calls a model deliberately outside a job.
  def outside(&block) = mark(:outside, &block)

  # Test-harness pair for a whole test: `enter` in setup, `leave` in teardown. Nested marks
  # restore to the state this entered from, so one-call helpers still work inside such a test.
  def enter(state = :inside)
    (Fiber[:ai_capsule_stack] ||= []).push(Fiber[:ai_capsule])
    Fiber[:ai_capsule] = state
  end

  def leave
    Fiber[:ai_capsule] = Fiber[:ai_capsule_stack]&.pop
  end

  def check!
    return unless Rails.env.local?
    return if inside? || Fiber[:ai_capsule] == :outside

    raise Violation, "An AI call ran outside the AI capsule. Run it in a job on an AI queue (Ai::Routes.queue_for)."
  end

  def check_job!
    return unless Fiber[:ai_capsule] == :wrong_queue

    message = "An AI call ran in a job outside the AI queues. Queue the job with Ai::Routes.queue_for."
    raise Violation, message if Rails.env.local?

    Rails.logger.warn("[Ai::Capsule] #{message}")
  end

  def mark(state)
    previous = Fiber[:ai_capsule]
    Fiber[:ai_capsule] = state
    yield
  ensure
    Fiber[:ai_capsule] = previous
  end
  private_class_method :mark
end
