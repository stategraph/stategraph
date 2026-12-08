-- Read the node that performed a work manifest, with no hold on its row.  This
-- read decides which row a later lock takes; it does not take it.  Two results
-- of one node would otherwise serialize their whole transaction on this row,
-- and every read that gathers the comment of a result comes after this one.
-- select_compute_node.sql takes the hold, and the result pass takes it at the
-- write.
select
    cn.id,
    cn.state,
    cn.capabilities,
    to_char(cn.created_at, 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"'),
    to_char(cn.updated_at, 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"')
from compute_nodes as cn
inner join compute_node_work as cnw on cnw.compute_node = cn.id
where cnw.work_manifest = $work_manifest_id
