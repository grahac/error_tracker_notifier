defmodule ErrorTrackerNotifier.DeliveryTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  defmodule RaisingMailer do
    def deliver(_email), do: raise("mailer down")
  end

  @occurrence %{
    id: 1,
    error_id: 42,
    reason: "boom",
    context: %{},
    stacktrace: %{lines: []}
  }

  setup do
    original = Application.get_all_env(:error_tracker_notifier)

    on_exit(fn ->
      for {key, _} <- Application.get_all_env(:error_tracker_notifier),
          do: Application.delete_env(:error_tracker_notifier, key)

      Application.put_all_env(error_tracker_notifier: original)
    end)

    ErrorTrackerNotifier.TestHelpers.stop_notifier()

    configure(
      notification_type: :discord,
      webhook_url: "https://discord.test/webhook",
      telegram_bot_token: "token",
      telegram_chat_id: "chat",
      from_email: "from@example.com",
      to_email: "to@example.com",
      mailer: RaisingMailer,
      base_url: "https://example.com",
      throttle_seconds: 60,
      retry_delays: [1, 1]
    )

    start_supervised!(ErrorTrackerNotifier)
    :ok
  end

  test "sends the Discord error ID as a string" do
    respond_with([204])
    assert [{:ok, _}] = notify()
    assert_receive {:request, "discord.test", body}, 1_000
    assert %{"embeds" => [%{"fields" => fields}]} = body
    assert %{"value" => "42"} = Enum.find(fields, &(&1["name"] == "Error ID"))
  end

  test "retries a failed send, then stops once it succeeds" do
    respond_with([500, 204])

    capture_log(fn ->
      assert [{:error, _}] = notify()
      assert_receive {:request, _, _}, 1_000
      assert_receive {:request, _, _}, 1_000
      refute_receive {:request, _, _}, 50
    end)
  end

  test "retries when the connection fails" do
    respond_with([:timeout, 204])

    capture_log(fn ->
      assert [{:error, "HTTP request failed: timeout"}] = notify()
      assert_receive {:request, _, _}, 1_000
      assert_receive {:request, _, _}, 1_000
    end)
  end

  test "gives up after the last delay" do
    respond_with([500, 500, 500])

    log =
      capture_log(fn ->
        notify()
        for _ <- 1..3, do: assert_receive({:request, _, _}, 1_000)
        refute_receive {:request, _, _}, 50
        :sys.get_state(ErrorTrackerNotifier)
      end)

    assert log =~ "Giving up on discord notification for error 42"
  end

  test "retries only the channel that failed" do
    configure(notification_type: [:discord, :telegram])
    respond_with([500, 200, 204])

    capture_log(fn ->
      assert [{:error, _}, {:ok, _}] = notify()
      assert_receive {:request, "discord.test", _}, 1_000
      assert_receive {:request, "api.telegram.org", _}, 1_000
      assert_receive {:request, "discord.test", _}, 1_000
      refute_receive {:request, _, _}, 50
    end)
  end

  test "a raising mailer does not block Discord" do
    configure(notification_type: [:email, :discord], retry_delays: [])
    respond_with([204])

    capture_log(fn ->
      assert [{:error, %RuntimeError{}}, {:ok, _}] = notify()
      assert_receive {:request, "discord.test", _}, 1_000
    end)
  end

  test "shortens an error message Discord would reject for length" do
    respond_with([204])
    occurrence = %{@occurrence | reason: String.duplicate("x", 5_000)}
    assert [{:ok, _}] = ErrorTrackerNotifier.send_occurrence_notification(occurrence, "Error")
    assert_receive {:request, _, %{"embeds" => [%{"description" => description}]}}, 1_000
    assert String.length(description) < 4_096
  end

  test "does not notify for muted errors" do
    respond_with([204])
    event = [:error_tracker, :occurrence, :new]
    metadata = %{occurrence: @occurrence, error: %{id: 42}}

    :telemetry.execute(event, %{}, Map.put(metadata, :muted, true))
    :sys.get_state(ErrorTrackerNotifier)
    refute_received {:request, _, _}

    :telemetry.execute(event, %{}, Map.put(metadata, :muted, false))
    assert_receive {:request, _, _}, 1_000
  end

  defp notify, do: ErrorTrackerNotifier.send_occurrence_notification(@occurrence, "Error")

  defp configure(config), do: Application.put_all_env(error_tracker_notifier: config)

  # Answers requests with each response in turn and reports them to the test.
  defp respond_with(responses) do
    test_pid = self()
    queue = start_supervised!({Agent, fn -> responses end})

    plug = fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:request, conn.host, Jason.decode!(body)})

      case Agent.get_and_update(queue, fn [next | rest] -> {next, rest} end) do
        :timeout -> Req.Test.transport_error(conn, :timeout)
        status when status == 204 -> Plug.Conn.send_resp(conn, 204, "")
        status -> Plug.Conn.send_resp(conn, status, ~s({"ok": true}))
      end
    end

    configure(req_options: [plug: plug])
  end
end
