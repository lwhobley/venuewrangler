/// Whether a database error means someone else changed the record first, so the person should look
/// again rather than repeat the same action. `40001` is what servers sent before `PT409`.
bool isEditConflict(String? code) => code == 'PT409' || code == '40001';
