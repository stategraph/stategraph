(* The daily tenant retention task: it keeps the schedule of the deletions of closed tenants in
   [tenant_deletions] and, in the [`Delete] mode of {!Sgs_config.tenant_retention_mode}, deletes
   the data of the tenants whose deletion is due.

   A deletion is due {!Sgs_config.tenant_retention_days} days after the tenant was closed, and no
   sooner than {!Sgs_config.tenant_retention_notice_days} days after the tenant went on the
   schedule.  A tenant with a hold, or that is no longer closed, is not deleted.

   The state of a tenant cannot go while the HCL of another tenant names it as a remote state.  So
   a tenant goes in a batch with each tenant whose HCL names one of its states, and with each tenant
   whose HCL names a state of those, and so on: two tenants that name the states of each other go
   together.  A batch goes when each of its tenants is due.  Until then its tenant is blocked: the
   run logs it, takes none of the run's deletions for it, and goes on with the next tenant.

   Each deletion is one transaction that locks the tenants of the batch and their schedule rows,
   deletes every row of the tenants, deletes or blanks the members that belong to no tenant any
   more, and records the time and the number of deleted rows of each table on each schedule row.
   The rows of a batch of more than one tenant are the rows of the whole batch, and [batch] lists
   its tenants:

   {v
     { "tenants": 2, "states": 3, ..., "batch": [ "<tenant id>", "<tenant id>" ] }
   v} *)

type settings = {
  mode : [ `Off | `Schedule | `Delete ];
  days : int;
  notice_days : int;
}

val settings_of_config : Sgs_config.t -> settings

(** What one run did: the tenants it put on the schedule and took off it, the tenants it deleted
    with the number of deleted rows of each table, the due tenants whose batch holds a tenant that
    is not due, and the deletions that failed. *)
type counts = {
  scheduled : int;
  unscheduled : int;
  deleted : (Uuidm.t * Yojson.Safe.t) list;
  blocked : int;
  failed : int;
}

(** The scheduler kind of the task. *)
val kind : string

(** The key of the run's advisory lock. *)
val advisory_lock_key : int32

(** The most tenants one run deletes, a failed deletion counted as one tenant. A batch that starts
    under the limit goes whole. *)
val max_deletions_per_run : int

(** [run_counts settings storage] runs the task once. [None]: the mode is [`Off], another runner
    holds the run's lock, or the schedule could not be updated. A failure is logged and never
    raised; a failed deletion rolls back and is due again on the next run. *)
val run_counts : settings -> Sgs_storage.t -> counts option Abb.Future.t

(** The scheduled kind: [run_counts] with the settings of the config, counts discarded. *)
val run : Sgs_config.t -> Sgs_storage.t -> Pgsql_io.t -> Yojson.Safe.t -> unit Abb.Future.t
