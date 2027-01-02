require "test_helper"

class Ai::Health::WorkerTest < ActiveSupport::TestCase
  test "a worker is described by the labels it gave itself, and a process without AI threads isn't listed" do
    labels = Ai::Health::Worker.labels(loaded: { source: :config_file, digest: "abc" }, threads: 3, tracing: :metadata)
    processes("one:1:x" => labels, "two:2:y" => [ "reliable" ])

    worker = Ai::Health::Worker.all.sole

    assert_equal [ "one:1", "config_file", "abc", 3, "metadata" ], [ worker.name, worker.source, worker.digest, worker.threads, worker.tracing ]
  end

  test "workers that loaded different files disagree; one that stopped no longer counts" do
    processes("one:1:x" => labels("aaa"), "two:2:y" => labels("bbb"))
    assert Ai::Health.new.workers_disagree?

    processes("two:2:y" => labels("bbb"))
    assert_not Ai::Health.new.workers_disagree?
  end

  test "two AI workers share a local host only with local chat first on" do
    processes("one:1:x" => labels("aaa"), "two:2:y" => labels("aaa"))
    assert_not Ai::Health.new.workers_share_local_host?

    Ai::Config.any_instance.stubs(:local_chat_first).returns(true)
    assert Ai::Health.new.workers_share_local_host?
  end

  test "no workers, rather than an error, when Redis can't be read" do
    Sidekiq::ProcessSet.stubs(:new).raises(RedisClient::CannotConnectError)

    assert_empty Ai::Health::Worker.all
  end

  private
    def labels(digest) = Ai::Health::Worker.labels(loaded: { source: :config_file, digest: }, threads: 3, tracing: :off)

    def processes(labels_by_identity)
      Sidekiq::ProcessSet.stubs(:new).returns(labels_by_identity.map { |identity, labels| stub(identity:, labels:) })
    end
end
