defmodule Valimc.WorldJobsTest do
  # A slot worker is watched like every job (VMC-077y): one killed from
  # outside fails through its monitor and its owner frees the slot.
  use ExUnit.Case, async: true
  alias Valimc.World.Jobs

  test "a killed slot worker fails through its monitor and frees its slot" do
    name = :"jobs_test_#{System.unique_integer([:positive])}"
    Jobs.init_slots!(name, 1)
    wrap = &{:tagged, &1}

    {:ok, jobs, job} =
      Jobs.start(%Jobs{}, :work, fn -> Process.sleep(:infinity) end, slots: name, wrap: wrap)

    assert {:error, {:retry, :workers_busy}} =
             Jobs.start(jobs, :other, fn -> :ok end, slots: name)

    Process.exit(job.pid, :kill)
    assert_receive {{:tagged, :job_down}, ref, :process, _, :killed}
    assert {:ok, %{kind: :work}, jobs} = Jobs.down(jobs, ref, :killed)

    {:ok, _jobs, %{token: token}} =
      Jobs.start(jobs, :other, fn -> :done end, slots: name, wrap: wrap)

    assert_receive {:tagged, {:job, :other, ^token, :done}}
  end

  # A section moves on and its old owner stops between the worker's look at
  # the route and its send: nobody gets the report (a login then waited for
  # its chunks for good).
  test "a job whose report went to a stopped owner is given up" do
    {gone, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^gone, _}
    name = :"jobs_test_#{System.unique_integer([:positive])}"
    Jobs.init_slots!(name, 1)

    {:ok, jobs, %{token: token}} =
      Jobs.start(%Jobs{}, :work, fn -> :done end,
        slots: name,
        wrap: &{:tagged, &1},
        reply_to: fn -> gone end
      )

    assert_receive {{:tagged, :job_down}, ref, :process, _, reason}
    assert :none = Jobs.down(jobs, ref, reason)
    assert_receive {:tagged, {:job_deadline, :work, ^token}}, 15_000
    assert {:ok, %{kind: :work}, jobs} = Jobs.expire(jobs, :work, token)
    refute Jobs.running?(jobs, :work)
  end
end
