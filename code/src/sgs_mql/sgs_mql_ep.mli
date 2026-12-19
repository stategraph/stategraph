(** {0 MQL Endpoint}

    This endpoint provides an interface to the database using a subset of SQL, called MQL.

    For input, the endpoint takes:

    - Query (required) - An MQL string

    - Timezone (optional) - Perform the query based on a particular timezone.

    - Page (optional) - Which page to start the query from, this is only valid if the query can be
      automatically paginated. A [page] value that is not the JSON of a page cursor is refused with
      a 404 and logged.

    - Sensitive (optional) - Ask for the values of the states the caller holds the read-sensitive
      grant for, instead of the mask. It defaults to [false], which masks them. The route decodes it
      while it matches, so a value other than [true] or [false] matches no route and the server
      answers 404.

    - Mask policy - [hcl], [tf_module_hcl] and the [hcl_set] log echo are served as stored; [tfvars]
      and state values stay masked, except in the states the caller holds the read-sensitive grant
      for when the request sets [sensitive=true].

    {0 Row limit and default truncation}

    A query may carry its own [LIMIT]. If it does not, the endpoint applies a server [default_limit]
    of {b 20} rows; an explicit [LIMIT] is in turn capped at [max_limit] of {b 1000}. Both values
    are also published in the schema endpoint payload ({!Schema.run} / [mql-schema-response]) so
    clients can discover them rather than hard-coding the magic numbers.

    When a query with {e no} explicit [LIMIT] matches more rows than [default_limit], the response
    is truncated by the server default. That response is otherwise indistinguishable from one that
    asked for [limit 20] and has a next page, so the endpoint sets the header
    [mql-default-limit-applied: 20] in {e exactly} that case (and never when the caller named its
    own [LIMIT]). A consumer that treats an unbounded result as complete (counts/sums/derives from
    it) can key on this header to paginate or fail loudly instead of silently undercounting. The
    flag is also surfaced programmatically on {!Sgs_mql_paged.page.default_limit_applied}.

    {0 Pagination}

    Because the input to this endpoint is raw MQL, which is a subset of SQL, pagination is not
    always possible.

    In order to automatically paginate, the query must have an [ORDER BY] clause. The [ORDER BY]
    clause must only contain identifiers or field selects. For example [ORDER BY foo] or
    [ORDER BY foo, bar, baz] or [ORDER BY foo.bar, bam.zoom].

    If a query has more than one page, the results of the query are returned and the header
    [mql-pagination-error] is set describing why the query cannot be paginated.

    List of pagination errors:

    - [COLUMN_NOT_IN_ROW <col name>] - The column in the order by cannot be found in the row.
    - [ORDER_BY_COL_NOT_IDENTIFIER <expr>] - The [ORDER BY] as an expression in it.
    - [ORDER_BY_MISSING] - There is no [ORDER BY] clause in the query.

    {0 Errors}

    Given the expressiveness of the endpoint there are numerous errors that a request can result in.
    These are returned as a [Bad_request_err] type.

    List of errors:

    - [APPLY_PAGE_ERR] - The provided page did not correspond to the query and could not be applied.
    - [TABLE_ACCESS_ERR] - The query attempts to access a table that is outside the white list.
    - [FUNC_ACCESS_ERR] - The query attempts to use a function that is outside the white list.
    - [AMBIGUOUS_COLUMN_ERR] - A column referenced in the query is ambiguous.
    - [UNKNOWN_COLUMN_ERR] - A column referenced in the query does not exist.
    - [INVALID_IDENTIFIER_ERR] - An identifier in the query is outside the permitted character set.
    - [QUERY_ERR] - The query failed while the underlying database was executing it.
    - [TIMEOUT_ERR] - The query took too long to execute and was timed out. *)

(** [run config storage page tz q sensitive] is the handler of [GET /api/v1/mql]. Its arguments are
    the query parameters in the order the generated route of api.json gives them, which is the order
    of the parameters in that schema.

    api.json declares [page] as an array, so it arrives as its raw strings and the handler decodes
    the first one; a value that is not the JSON of a {!Mql_to_pgsql.Page.t} is answered with the
    same bare 404 that the route gave when it decoded the parameter itself. *)
val run :
  Sgs_config.t ->
  Sgs_storage.t ->
  string list option ->
  string option ->
  string ->
  bool option ->
  Brtl_rtng.Handler.t

module Schema : sig
  val run : Sgs_config.t -> Brtl_rtng.Handler.t
end

module Tests : sig
  (** The {!Schema.run} response body per variant. *)
  val response_json : Yojson.Safe.t

  val response_json_orchestration : Yojson.Safe.t

  (** The HTTP status that {!run} gives for an error of the MQL core. A query from outside that MQL
      or the compiler refuses is the caller's fault and gets [`Bad_request]. An audit failure or a
      database failure is a fault of the server and gets [`Internal_server_error]. The integration
      tests call the MQL core directly, thus they use this function to check that no adversarial
      query gets a 500. *)
  val status_of_err : [< Sgs_mql_paged.query_err ] -> Cohttp.Code.status_code
end
