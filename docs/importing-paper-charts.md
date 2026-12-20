# Moving paper charts in

How to type a clinic's paper records into a spreadsheet so they import the
first time. Checked on 2026-12-20 with ten made-up patients, their visits and
their teeth, into a throwaway database.

Save as CSV, then in the admin app use Import, in this order: **patients**,
then **visits**, then **dental chart** (the last two look patients up, so the
patients must be in first). Every import is checked before anything is saved,
says what is wrong row by row, and can be undone.

## Patients

Give every patient a **chart number**. It is how visits and teeth find the
right person when two share a name.

| Column | Type it as |
|---|---|
| Chart no., Name, Phone, Address, Occupation | As on the chart. "Dela Cruz, Juan Jr." is fine |
| Birthday | `3/14/1985`, `Mar 14, 1985` or `14-Jun-74`. A year alone is refused: leave it blank |
| Sex | F or M |
| Allergies, Medical history | A list: `Penicillin, aspirin` |
| Balance | What they still owe, in pesos |
| Notes / Remarks | Anything else. Doctors and admins only |

**If a row has anything from the medical form** (allergies, medical history,
medicines, a parent or guardian), it also needs:

| Column | Why |
|---|---|
| Signed by | The name on the signed form: this is the consent record (RA 10173). Never fill it in for someone who did not sign |
| Signed on | The date on the form |
| Under treatment | Yes or No |
| Takes medications | Yes or No |

A child also needs **Guardian**, **Guardian relationship** (Parent or
Guardian) and **Guardian phone**.

No signed form for a patient? Import only their name, contact details and
chart number, and have them fill in the form on the tablet at the next visit.

## Visits

Chart no., Date, Doctor, Service; Notes if there are any.

## Dental chart

One row per tooth: Chart no., Tooth, Surfaces, Treatment, Status (On exam,
Planned or Done), Date. A bridge over 11–21 is one row for each tooth.
