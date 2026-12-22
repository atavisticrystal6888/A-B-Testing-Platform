defmodule ExperimentHubWeb.PowerEstimateController do
  @moduledoc """
  Pre-launch power/sample-size calculator (Roadmap #5).

  Thin proxy to the statistical engine's `POST /stats/v1/power`, augmented
  with a tenant traffic estimate so the dashboard can show "~D days"
  alongside the raw sample size before an experiment is even created.
  """
  use ExperimentHubWeb, :controller

  require Logger

  alias ExperimentHub.Analytics

  @doc """
  POST /api/v1/power-estimate

  Body: `%{"baseline_rate" => float, "mde" => float, "significance_level" =>
  float, "power" => float, "num_variants" => integer}`.

  `mde` is relative to the baseline (0.10 means "10% better than today"), as
  the dashboard labels it. The engine's `minimum_detectable_effect` is an
  absolute difference in rates (see statistical_engine/src/models/power.py),
  so it is converted here: a 15% lift on a 10% baseline is 0.015, not 0.15.
  """
  def create(conn, params) do
    case absolute_effect(params["baseline_rate"], params["mde"]) do
      {:ok, effect} -> request_estimate(conn, params, effect)
      :error -> invalid_input(conn)
    end
  end

  # The engine cannot size a test whose target rate is 100% or more; it fails
  # with a 500, which would read as an outage instead of a bad input.
  defp absolute_effect(baseline_rate, mde) when is_number(baseline_rate) and is_number(mde) do
    effect = baseline_rate * mde
    if baseline_rate + effect < 1, do: {:ok, effect}, else: :error
  end

  defp absolute_effect(_baseline_rate, _mde), do: :error

  defp request_estimate(conn, params, effect) do
    tenant_id = conn.assigns[:current_scope].tenant_id

    engine_request = %{
      baseline_rate: params["baseline_rate"],
      minimum_detectable_effect: effect,
      significance_level: params["significance_level"] || 0.05,
      power: params["power"] || 0.80,
      num_variants: params["num_variants"] || 2
    }

    headers = [
      {"content-type", "application/json"},
      {"x-internal-key", internal_api_key()}
    ]

    req_opts =
      [json: engine_request, headers: headers, receive_timeout: 10_000] ++
        stat_engine_req_options()

    case Req.post("#{stat_engine_url()}/stats/v1/power", req_opts) do
      {:ok, %{status: 200, body: body}} ->
        total_sample_size = body["total_sample_size"]

        conn
        |> put_status(200)
        |> json(%{
          data: %{
            sample_size_per_variant: body["sample_size_per_variant"],
            total_sample_size: total_sample_size,
            estimated_days: estimated_days(total_sample_size, tenant_id)
          }
        })

      {:ok, %{status: status, body: body}} when status in 400..499 ->
        # The engine's Pydantic validation rejected the request (e.g.
        # baseline_rate/mde out of range) — this is a bad-input problem, not
        # an outage, so it must not read as "the engine is down".
        Logger.warning(
          "Power estimate: engine rejected the request (#{status}): #{inspect(body)}"
        )

        invalid_input(conn)

      {:ok, %{status: status, body: body}} ->
        Logger.error("Power estimate: engine returned #{status}: #{inspect(body)}")
        bad_gateway(conn)

      {:error, reason} ->
        Logger.error("Power estimate: engine unreachable: #{inspect(reason)}")
        bad_gateway(conn)
    end
  end

  defp invalid_input(conn) do
    conn
    |> put_status(422)
    |> json(%{
      error: "invalid_input",
      message: "Check your inputs and try again."
    })
  end

  defp bad_gateway(conn) do
    conn
    |> put_status(502)
    |> json(%{
      error: "bad_gateway",
      message: "The statistical engine is unavailable right now. Please try again shortly."
    })
  end

  defp estimated_days(total_sample_size, tenant_id) do
    case Analytics.recent_assignment_rate(tenant_id) do
      rate when is_number(rate) and rate > 0 ->
        Kernel.ceil(total_sample_size / rate)

      _ ->
        nil
    end
  end

  defp stat_engine_url do
    Application.get_env(:experiment_hub, :stat_engine_url, "http://localhost:8000")
  end

  defp internal_api_key do
    Application.get_env(:experiment_hub, :stat_engine_api_key, "dev-internal-key")
  end

  defp stat_engine_req_options do
    Application.get_env(:experiment_hub_web, :stat_engine_req_options, [])
  end
end
