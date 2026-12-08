-- RFD 3223: the provisioning SQL writes to the orchestration tables of the
-- schema orchestration. The schema terrateam_admin held the foreign tables of
-- the bridge for the provisioning writes, and nothing reads it any more.
drop schema if exists terrateam_admin cascade;
