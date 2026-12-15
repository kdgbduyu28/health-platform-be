-- Index every foreign key that had no index leading with its columns.
--
-- Postgres indexes the referenced side of a foreign key (it must be unique)
-- but not the referencing side. Without one, deleting or re-keying a parent
-- row (a profile, a visit, a chart) scans the whole child table to check or
-- cascade, and joins from child to parent can't use an index. The 64 below
-- are the ones Supabase's performance advisor reports as unindexed_foreign_keys
-- on the live project (2026-12-15), and the same set a catalog query finds
-- after applying every migration here.
--
-- Most are audit columns (created_by, voided_by, …) pointing at profiles, and
-- the composite "…_in_clinic" keys that pin a row's chart, visit or doctor to
-- its clinic. Each index is in the foreign key's own column order.
--
-- Plain CREATE INDEX (not CONCURRENTLY: migrations run in a transaction). The
-- tables are small enough that the brief write lock is not noticeable, but
-- apply this outside clinic hours.

create index if not exists appointments_created_by_idx on public.appointments (created_by);  -- appointments_created_by_fkey
create index if not exists appointments_doctor_id_clinic_id_idx on public.appointments (doctor_id, clinic_id);  -- appointments_doctor_matches_clinic
create index if not exists appointments_patient_id_clinic_id_idx on public.appointments (patient_id, clinic_id);  -- appointments_patient_matches_clinic
create index if not exists appointments_rescheduled_by_idx on public.appointments (rescheduled_by);  -- appointments_rescheduled_by_fkey
create index if not exists appointments_service_id_clinic_id_idx on public.appointments (service_id, clinic_id);  -- appointments_service_matches_clinic
create index if not exists chart_attachments_appointment_id_clinic_id_idx on public.chart_attachments (appointment_id, clinic_id);  -- chart_attachments_appointment_in_clinic
create index if not exists chart_attachments_clinic_id_idx on public.chart_attachments (clinic_id);  -- chart_attachments_clinic_id_fkey
create index if not exists chart_attachments_created_by_idx on public.chart_attachments (created_by);  -- chart_attachments_created_by_fkey
create index if not exists chart_attachments_patient_id_clinic_id_idx on public.chart_attachments (patient_id, clinic_id);  -- chart_attachments_patient_in_clinic
create index if not exists chart_notes_patient_id_clinic_id_idx on public.chart_notes (patient_id, clinic_id);  -- chart_notes_patient_matches_clinic
create index if not exists chart_notes_updated_by_idx on public.chart_notes (updated_by);  -- chart_notes_updated_by_fkey
create index if not exists clinic_memberships_clinic_id_idx on public.clinic_memberships (clinic_id);  -- clinic_memberships_clinic_id_fkey
create index if not exists clinics_type_idx on public.clinics (type);  -- clinics_type_fkey
create index if not exists data_exports_created_by_idx on public.data_exports (created_by);  -- data_exports_created_by_fkey
create index if not exists dental_chart_entries_created_by_idx on public.dental_chart_entries (created_by);  -- dental_chart_entries_created_by_fkey
create index if not exists dental_chart_entries_patient_id_clinic_id_idx on public.dental_chart_entries (patient_id, clinic_id);  -- dental_chart_entries_patient_matches_clinic
create index if not exists dental_chart_entries_updated_by_idx on public.dental_chart_entries (updated_by);  -- dental_chart_entries_updated_by_fkey
create index if not exists dental_chart_entries_appointment_id_clinic_id_patient_id_idx on public.dental_chart_entries (appointment_id, clinic_id, patient_id);  -- dental_chart_entries_visit_matches_chart
create index if not exists doctor_time_off_created_by_idx on public.doctor_time_off (created_by);  -- doctor_time_off_created_by_fkey
create index if not exists doctor_time_off_doctor_id_clinic_id_idx on public.doctor_time_off (doctor_id, clinic_id);  -- doctor_time_off_doctor_in_clinic
create index if not exists estimate_items_dental_entry_id_idx on public.estimate_items (dental_entry_id);  -- estimate_items_dental_entry_id_fkey
create index if not exists estimate_items_estimate_id_clinic_id_idx on public.estimate_items (estimate_id, clinic_id);  -- estimate_items_estimate_in_clinic
create index if not exists estimate_items_service_id_clinic_id_idx on public.estimate_items (service_id, clinic_id);  -- estimate_items_service_in_clinic
create index if not exists expenses_created_by_idx on public.expenses (created_by);  -- expenses_created_by_fkey
create index if not exists expenses_voided_by_idx on public.expenses (voided_by);  -- expenses_voided_by_fkey
create index if not exists import_batches_created_by_idx on public.import_batches (created_by);  -- import_batches_created_by_fkey
create index if not exists import_batches_undone_by_idx on public.import_batches (undone_by);  -- import_batches_undone_by_fkey
create index if not exists invoice_items_invoice_id_clinic_id_idx on public.invoice_items (invoice_id, clinic_id);  -- invoice_items_invoice_in_clinic
create index if not exists invoice_items_service_id_clinic_id_idx on public.invoice_items (service_id, clinic_id);  -- invoice_items_service_in_clinic
create index if not exists invoices_appointment_id_clinic_id_idx on public.invoices (appointment_id, clinic_id);  -- invoices_appointment_in_clinic
create index if not exists invoices_created_by_idx on public.invoices (created_by);  -- invoices_created_by_fkey
create index if not exists invoices_issued_by_idx on public.invoices (issued_by);  -- invoices_issued_by_fkey
create index if not exists invoices_patient_id_clinic_id_idx on public.invoices (patient_id, clinic_id);  -- invoices_patient_in_clinic
create index if not exists invoices_voided_by_idx on public.invoices (voided_by);  -- invoices_voided_by_fkey
create index if not exists notifications_appointment_id_idx on public.notifications (appointment_id);  -- notifications_appointment_id_fkey
create index if not exists notifications_clinic_id_idx on public.notifications (clinic_id);  -- notifications_clinic_id_fkey
create index if not exists patient_intakes_patient_id_clinic_id_idx on public.patient_intakes (patient_id, clinic_id);  -- patient_intakes_chart_matches_clinic
create index if not exists patient_intakes_updated_by_idx on public.patient_intakes (updated_by);  -- patient_intakes_updated_by_fkey
create index if not exists patients_created_by_idx on public.patients (created_by);  -- patients_created_by_fkey
create index if not exists payments_invoice_id_clinic_id_idx on public.payments (invoice_id, clinic_id);  -- payments_invoice_in_clinic
create index if not exists payments_received_by_idx on public.payments (received_by);  -- payments_received_by_fkey
create index if not exists payments_voided_by_idx on public.payments (voided_by);  -- payments_voided_by_fkey
create index if not exists prescriptions_appointment_id_clinic_id_idx on public.prescriptions (appointment_id, clinic_id);  -- prescriptions_appointment_in_clinic
create index if not exists prescriptions_created_by_idx on public.prescriptions (created_by);  -- prescriptions_created_by_fkey
create index if not exists prescriptions_doctor_id_clinic_id_idx on public.prescriptions (doctor_id, clinic_id);  -- prescriptions_doctor_in_clinic
create index if not exists prescriptions_patient_id_clinic_id_idx on public.prescriptions (patient_id, clinic_id);  -- prescriptions_patient_in_clinic
create index if not exists prescriptions_voided_by_idx on public.prescriptions (voided_by);  -- prescriptions_voided_by_fkey
create index if not exists privacy_requests_profile_id_idx on public.privacy_requests (profile_id);  -- privacy_requests_profile_id_fkey
create index if not exists privacy_requests_resolved_by_idx on public.privacy_requests (resolved_by);  -- privacy_requests_resolved_by_fkey
create index if not exists recall_reminders_clinic_id_idx on public.recall_reminders (clinic_id);  -- recall_reminders_clinic_id_fkey
create index if not exists sms_outbox_appointment_id_idx on public.sms_outbox (appointment_id);  -- sms_outbox_appointment_id_fkey
create index if not exists sms_outbox_person_id_idx on public.sms_outbox (person_id);  -- sms_outbox_person_id_fkey
create index if not exists staff_invites_created_by_idx on public.staff_invites (created_by);  -- staff_invites_created_by_fkey
create index if not exists staff_invites_decided_by_idx on public.staff_invites (decided_by);  -- staff_invites_decided_by_fkey
create index if not exists staff_invites_doctor_id_idx on public.staff_invites (doctor_id);  -- staff_invites_doctor_id_fkey
create index if not exists staff_invites_redeemed_by_idx on public.staff_invites (redeemed_by);  -- staff_invites_redeemed_by_fkey
create index if not exists treatment_estimates_created_by_idx on public.treatment_estimates (created_by);  -- treatment_estimates_created_by_fkey
create index if not exists treatment_estimates_decided_by_idx on public.treatment_estimates (decided_by);  -- treatment_estimates_decided_by_fkey
create index if not exists treatment_estimates_invoice_id_clinic_id_idx on public.treatment_estimates (invoice_id, clinic_id);  -- treatment_estimates_invoice_in_clinic
create index if not exists treatment_estimates_patient_id_clinic_id_idx on public.treatment_estimates (patient_id, clinic_id);  -- treatment_estimates_patient_in_clinic
create index if not exists treatment_estimates_sent_by_idx on public.treatment_estimates (sent_by);  -- treatment_estimates_sent_by_fkey
create index if not exists treatment_estimates_voided_by_idx on public.treatment_estimates (voided_by);  -- treatment_estimates_voided_by_fkey
create index if not exists visit_notes_appointment_id_clinic_id_idx on public.visit_notes (appointment_id, clinic_id);  -- visit_notes_appointment_matches_clinic
create index if not exists visit_notes_updated_by_idx on public.visit_notes (updated_by);  -- visit_notes_updated_by_fkey
