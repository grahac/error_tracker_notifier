defmodule ErrorTrackerNotifier.HTTP do
  @moduledoc false

  # Req's own retries are off because they sleep in the notifier process and would
  # hold up every other alert. ErrorTrackerNotifier schedules retries instead.
  def post_json(url, payload) do
    [
      url: url,
      json: payload,
      retry: false,
      redirect: false,
      decode_body: false,
      receive_timeout: 5_000,
      connect_options: [timeout: 5_000]
    ]
    |> Keyword.merge(Application.get_env(:error_tracker_notifier, :req_options, []))
    |> Req.post()
    |> case do
      {:ok, response} ->
        {:ok, response}

      {:error, exception} ->
        {:error, "HTTP request failed: #{Exception.message(exception)}"}
    end
  end
end
