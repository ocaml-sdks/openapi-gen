(* The curl side: the transfers share one multi handle, driven by a
   worker thread (Openapi_curl). Its events come back as external jobs of
   the scheduler: thread-safe, and they never wait for the Async lock, so
   the worker never waits for Async. (Thread_safe.run_in_async would take
   the lock: the worker would stall while a cycle runs, and could deadlock
   with an [exit] made while holding it, which joins the worker.) The
   scheduler is the one current when this module is initialised. *)
open Async_kernel

module Curl_transfer = Openapi_curl.Make (struct
  let scheduler = Async_kernel_scheduler.Private.t ()

  let post f =
    Async_kernel_scheduler.Private.thread_safe_enqueue_external_job scheduler
      Execution_context.main f ()

  let error e = Monitor.send_exn Monitor.main e
end)

type t = Curl_transfer.t
type chunk = Openapi_curl.chunk = Chunk of string | End | Failed

type failure =
  [ `Transport of string | `Not_sent of string | `Unsendable of string ]

let times_attempts = false

let start ?upload ?idempotent ?decode ?timeout:_ ~on_head ~on_data ~on_done r =
  (* Async's scheduler, made now (in Async) if need be, so that the
     worker's jobs wake it up. *)
  ignore (Async_unix.Thread_safe.am_holding_async_lock () : bool);
  Curl_transfer.start ?upload ?idempotent ?decode ~on_head ~on_data
    ~on_done:(fun res -> on_done (Result.map_error (fun m -> `Transport m) res))
    r

let abort = Curl_transfer.abort
