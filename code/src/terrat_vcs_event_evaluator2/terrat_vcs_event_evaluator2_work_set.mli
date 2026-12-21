(** The rule that says, for one evaluation of a run, which dirspaces run now.

    A run is a set of dirspaces with an order over them. This module holds the part of that decision
    that depends on nothing but the run, what has been applied, and what the user asked for, so that
    it can be read and tested on its own. Everything around it -- the database, the VCS, access
    control -- stays in the builder tasks. *)

module Op : sig
  (** What the evaluation is for. The job types of the evaluator collapse onto these four, because
      only these four distinctions change the answer. *)
  type t =
    | Apply
        (** An apply or an autoapply. Only this one obeys [apply_after], because only this one
            applies. *)
    | Drift_plan
        (** A drift plan. It plans the whole run in one go and pays no attention to what is applied
            -- a dirspace whose last plan was clean can have drifted since -- with one exception: a
            run in which nothing at all is unapplied runs nothing. *)
    | Explicit_plan
        (** A plan whose tag query names dirspaces, which is what
            {!Terrat_tag_query.selects_dirspaces_only} answers. It selects from the first layer plus
            every applied dirspace of the run, so it reaches a dirspace that a layer selection would
            have dropped. Note this is every applied dirspace and not only the applied members of
            the first layer: an applied dirspace cannot break the order wherever it sits. *)
    | Layer_plan
        (** An autoplan, or a plan whose tag query does not name dirspaces, which includes the empty
            query. It takes the layer that runs next. *)
end

type t = {
  working_set_matches : Terrat_change_match3.Dirspace_config.t list;
      (** What this evaluation runs. *)
  all_unapplied_matches : Terrat_change_match3.Dirspace_config.t list list;
      (** The run that remains, in layers. Empty when the run is over. *)
  working_layer : Terrat_change_match3.Dirspace_config.t list;
      (** The first layer of the run that remains, before the tag query and before [apply_after].
          These are the dirspaces that nothing holds back any more. *)
  pruned : Terrat_data.Dirspace_set.t;
      (** The dirspaces of [all_matches] that the outputs of their dependencies removed from the
          run. They need no plan and no apply, thus the caller records them: a merged pull request
          must keep no lock for a dirspace that nothing asked it to apply. *)
}

(** Decide what runs now.

    [all_matches] is the whole run. [applied] is what has been applied, which includes a dirspace
    whose last plan found no changes. [dir_exists] answers whether a directory is still in the
    repository; a dirspace reached through an out-of-change apply can name a directory that was
    deleted since, and nothing can be done for it.

    The run that remains is put into layers again rather than keeping the boundaries it started
    with, so a dirspace waits for the dirspaces it depends on and for nothing else.

    [outputs] says what one dependency of the run has to offer an [outputs:] term, and it has three
    answers. [`Diff diff] is the baseline and the current outputs of an applied dirspace: the term
    is true when the path it names changed between them. [`Unchanged] is an applied dirspace that
    recorded no outputs because its plan had no changes, and no [outputs:] term matches it.
    [`No_comparison] is no answer at all, and there the term keeps its [dir:] meaning: a dirspace
    that has not been applied, and a run with nothing to compare.

    A dirspace that is in the run only because a [depends_on] with an [outputs:] term matched an
    applied dependency whose outputs did not change is pruned, and so is every dirspace that depends
    only on pruned ones.

    [file_changed] is the dirspaces whose own files changed. They are never pruned this way.
    [all_matches] alone cannot tell such a dirspace from one that is in the run only through
    [depends_on].

    [revived] is the dirspaces that the user brought back into the run: those that an explicit
    [terrateam plan dir:...] names, and those that have a plan or an apply in the pull request. A
    dirspace of [revived] that is in [all_matches] is never pruned this way. Its dependents are
    pruned by the same rule as every other dependent, thus the user can bring back a pruned branch
    one dirspace at a time. A dirspace of [revived] that is not in [all_matches] has no effect. *)
val make :
  outputs:(Terrat_dirspace.t -> [ `No_comparison | `Unchanged | `Diff of Terrat_output_diff.t ]) ->
  file_changed:Terrat_data.Dirspace_set.t ->
  revived:Terrat_data.Dirspace_set.t ->
  config:Terrat_change_match3.Config.t ->
  op:Op.t ->
  tag_query:Terrat_tag_query.t ->
  applied:Terrat_data.Dirspace_set.t ->
  dir_exists:(string -> bool) ->
  all_matches:Terrat_change_match3.Dirspace_config.t list list ->
  t

(** Whether one dirspace passes [apply_after] against [remaining], the run's unapplied dirspaces:
    every stack it lists in [apply_after] has left the run. The answer must agree with {!make} under
    [Op.Apply], so a decision to start an apply can not contradict the run. *)
val apply_after_is_satisfied :
  remaining:Terrat_change_match3.Dirspace_config.t list ->
  Terrat_change_match3.Dirspace_config.t ->
  bool

(** The stacks of the [apply_after] of one dirspace that are still unapplied in [remaining]. Empty
    means {!apply_after_is_satisfied}. The names are the ones the user wrote in the configuration,
    so the answer can be shown to them. *)
val unsatisfied_apply_after :
  remaining:Terrat_change_match3.Dirspace_config.t list ->
  Terrat_change_match3.Dirspace_config.t ->
  string list

(** Why an apply left out dirspaces the caller expected it to run. The two causes need two
    sentences, and only one of them is about layers at all. *)
type withholding =
  | Apply_after_unsatisfied of (Terrat_dirspace.t * string list) list
      (** The dirspace, and the [apply_after] stacks of it that are still unapplied. The caller must
          not answer with a command: that command computes the same working set and refuses again.
      *)
  | In_a_later_layer of Terrat_dirspace.t list
      (** [apply_after] does not hold it back. It waits for the layer it sits in. *)

(** Split [withheld], the dirspaces an apply was expected to run, by the reason {!make} under
    [Op.Apply] left them out. A dirspace that [apply_after] holds back answers
    {!Apply_after_unsatisfied} even when it also sits in a later layer, because that is the reason
    the user can act on. [Apply_after_unsatisfied] is never empty. *)
val withholding :
  remaining:Terrat_change_match3.Dirspace_config.t list ->
  Terrat_change_match3.Dirspace_config.t list ->
  withholding

(** Whether a [depends_on] of a dirspace in [all_matches] holds an [outputs:] term. Only then can
    {!make} prune on outputs, thus a caller reads the outputs only when this is [true]. *)
val uses_outputs : Terrat_change_match3.Dirspace_config.t list list -> bool

(** Does the work manifest that just covered [just_ran] leave something that can run now and could
    not before?

    This is the test that decides whether the evaluator starts another round on its own. It asks
    whether the first layer of the run gained a member, not whether [just_ran] and the first layer
    are disjoint: after an apply they are always disjoint, because an applied dirspace has already
    left the run.

    A plan therefore never starts a round of its own -- it leaves every dirspace it planned in the
    run, so the first layer is the one it already planned -- which is what keeps a run that plans
    the same layer over and over from looping.

    [just_ran] must be the work manifests of ONE round, not of the whole run. The evaluator gets
    that by creating a new job for each round and asking for that job's work manifests. A change
    that made a round reuse its predecessor's job would hand this function everything the run has
    ever covered, and the answer would stop meaning anything. *)
val next_round_ready :
  config:Terrat_change_match3.Config.t ->
  all_unapplied_matches:Terrat_change_match3.Dirspace_config.t list list ->
  just_ran:Terrat_dirspace.t list ->
  bool

(** Whether a plain [terrateam plan] starts the run again (RFD 2108): every dirspace of the run
    counts as unapplied and the run is planned from its first layer.

    [plain_plan] is a plan job with no kind and the empty tag query, which a layer continuation is
    too. The reset is the answer to a plan that has nothing to run, thus it needs a job that has
    made no plan work manifest yet ([planned] is [false]), nothing to run ([to_run] is empty) and no
    plan of the pull request in flight ([in_progress] is empty). A job that has planned is evaluated
    again for each of its results, and an empty [to_run] there means its own plans found no changes:
    those dirspaces count as applied. *)
val resets_run : plain_plan:bool -> planned:bool -> to_run:'a list -> in_progress:'b list -> bool
