import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';

import '../../../core/router/app_router.dart';
import '../../../core/services/client_profile_service.dart';
import '../../../core/services/contract_amendment_service.dart';
import '../../../core/services/contract_api_service.dart';
import '../../../core/services/contract_service.dart';
import '../../../core/services/contract_upload_service.dart';
import '../../../core/services/employee_profile_service.dart';
import '../../../core/services/invite_code_service.dart';
import '../../../core/services/job_completion_service.dart';
import '../../../core/services/password_reset_api_service.dart';
import '../../../core/services/reporting_service.dart';
import '../../../core/services/scheduled_work_service.dart';
import '../../../core/services/team_service.dart';
import '../../../core/services/time_entry_service.dart';
import '../../../models/client_profile.dart';
import '../../../models/contract_amendment.dart';
import '../../../models/employee_profile.dart';
import '../../../models/employment_contract.dart';
import '../../../models/invite_code.dart';
import '../../../models/job_completion_form.dart';
import '../../../models/scheduled_work.dart';
import '../../../models/team.dart';
import '../../../models/time_entry.dart';
import '../../../shared/utils/time_entry_pay_format.dart';
import '../../../shared/widgets/app_scaffold.dart';
import '../../../shared/widgets/archived_badge.dart';
import '../../../shared/widgets/contract_status_badge.dart';
import '../../../shared/widgets/csv_export_buttons.dart';
import '../../../shared/widgets/app_selection.dart';

/// owner-only admin hub: employee roster, teams, invite codes,
/// submitted job completion reports, and time entry review
class TeamAdminPage extends StatelessWidget {
  const TeamAdminPage({required this.role, this.authToken, super.key});

  final String role;
  final String? authToken;

  @override
  Widget build(BuildContext context) {
    if (role != 'owner') {
      return const SizedBox.shrink();
    }
    return DefaultTabController(
      length: 6,
      child: AppScaffold(
        title: 'Team',
        role: role,
        authToken: authToken,
        selectedRoute: AppRouter.teamAdmin,
        body: Column(
          children: [
            const Material(
              color: Colors.transparent,
              child: TabBar(
                isScrollable: true,
                tabs: [
                  Tab(text: 'Employees'),
                  Tab(text: 'Teams'),
                  Tab(text: 'Invite Codes'),
                  Tab(text: 'Job Completions'),
                  Tab(text: 'Time Entries'),
                  Tab(text: 'Contracts'),
                ],
              ),
            ),
            Expanded(
              child: TabBarView(
                children: [
                  const _EmployeesTab(),
                  const _TeamsTab(),
                  const _InviteCodesTab(),
                  _JobCompletionsTab(role: role, authToken: authToken),
                  const _TimeEntriesTab(),
                  _ContractsTab(authToken: authToken),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EmployeesTab extends StatefulWidget {
  const _EmployeesTab();

  @override
  State<_EmployeesTab> createState() => _EmployeesTabState();
}

class _EmployeesTabState extends State<_EmployeesTab> {
  Future<void> _confirmArchive(EmployeeProfile employee) async {
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Archive Employee'),
        content: Text(
          'Archive ${employee.fullName}? They\'ll be hidden from the active roster and from new '
          'job/team assignments. Their jobs, time entries, and pay history all stay on file — you '
          'can restore them from the Archived section any time.',
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Archive')),
        ],
      ),
    );
    if (confirmed != true) return;
    await EmployeeProfileService.archiveEmployee(employee.employeeId);
  }

  Future<void> _sendPasswordReset(EmployeeProfile employee) async {
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Send password reset?'),
        content: Text('Email ${employee.fullName} a link to choose a new password '
            '(${employee.email}). The link works once and expires in 60 minutes.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.of(context).pop(true), child: const Text('Send')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      final authToken = await FirebaseAuth.instance.currentUser?.getIdToken() ?? '';
      final result = await PasswordResetApiService.ownerSend(
        role: 'employee',
        profileId: employee.employeeId,
        authToken: authToken,
      );
      if (!mounted) return;
      await showAppDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(result.emailSent ? 'Reset link sent' : 'Email failed to send'),
          content: Text(result.emailSent
              ? 'Sent to ${result.email}. If it doesn\'t arrive, copy the link and text it to them. '
                  'Only share it with ${employee.fullName}.'
              : 'Copy the link and text it to ${employee.fullName} instead.'),
          actions: [
            TextButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: result.link));
                if (context.mounted) Navigator.of(context).pop();
              },
              child: const Text('Copy link'),
            ),
            FilledButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Done')),
          ],
        ),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('Could not send reset: ${error.toString().replaceFirst('Exception: ', '')}')));
    }
  }

  Widget _employeeCard(EmployeeProfile employee, List<Team> teams) {
    final currentTeam = teams.where((t) => t.id == employee.teamId).toList();

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Flexible(
                  child: Text(employee.fullName,
                      style: const TextStyle(fontWeight: FontWeight.w700)),
                ),
                const SizedBox(width: 8),
                Switch(
                  value: employee.active,
                  onChanged: (value) => EmployeeProfileService.setActive(
                      employee.employeeId, value),
                ),
                if ((employee.uid ?? '').isNotEmpty)
                  IconButton(
                    icon: const Icon(Icons.key_outlined),
                    tooltip: 'Send password reset',
                    onPressed: () => _sendPasswordReset(employee),
                  ),
                IconButton(
                  icon: const Icon(Icons.archive_outlined),
                  tooltip: 'Archive',
                  onPressed: () => _confirmArchive(employee),
                ),
              ],
            ),
            Text(employee.email, style: Theme.of(context).textTheme.bodySmall),
            Text(employee.phoneNumber,
                style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 8),
            DropdownButtonFormField<String>(
              initialValue: currentTeam.isEmpty ? null : currentTeam.first.id,
              decoration: const InputDecoration(
                  labelText: 'Team', border: OutlineInputBorder()),
              items: [
                const DropdownMenuItem<String>(
                    value: null, child: Text('Unassigned')),
                for (final team in teams)
                  DropdownMenuItem<String>(
                      value: team.id, child: Text(team.name)),
              ],
              onChanged: (value) =>
                  EmployeeProfileService.assignTeam(employee.employeeId, value),
            ),
            const SizedBox(height: 8),
            TextFormField(
              key: ValueKey('rate-${employee.employeeId}'),
              initialValue: employee.hourlyRate?.toStringAsFixed(2) ?? '',
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(
                  labelText: 'Hourly rate (\$)', border: OutlineInputBorder()),
              onFieldSubmitted: (value) => EmployeeProfileService.setHourlyRate(
                employee.employeeId,
                double.tryParse(value.trim()),
              ),
            ),
            const SizedBox(height: 8),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Row(
                children: [
                  const Text('Contract info', style: TextStyle(fontSize: 13)),
                  const SizedBox(width: 8),
                  ContractStatusBadge(employeeId: employee.employeeId),
                ],
              ),
              childrenPadding: const EdgeInsets.only(bottom: 8),
              children: [_ContractInfoFields(employee: employee)],
            ),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text('Personal & emergency info',
                  style: TextStyle(fontSize: 13)),
              childrenPadding: const EdgeInsets.only(bottom: 8),
              children: [_PersonalInfoFields(employee: employee)],
            ),
          ],
        ),
      ),
    );
  }

  Widget _archivedTile(EmployeeProfile employee) {
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        title: Row(
          children: [
            Flexible(child: Text(employee.fullName)),
            const SizedBox(width: 8),
            const ArchivedBadge(),
          ],
        ),
        subtitle: Text([employee.email, employee.phoneNumber]
            .where((s) => s.isNotEmpty)
            .join(' · ')),
        trailing: IconButton(
          icon: const Icon(Icons.unarchive_outlined),
          tooltip: 'Restore',
          onPressed: () =>
              EmployeeProfileService.unarchiveEmployee(employee.employeeId),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<EmployeeProfile>>(
      stream: EmployeeProfileService.watchAllProfiles(),
      builder: (context, employeeSnapshot) {
        final employees = employeeSnapshot.data ?? const <EmployeeProfile>[];

        return StreamBuilder<List<Team>>(
          stream: TeamService.watchAllTeams(),
          builder: (context, teamSnapshot) {
            final teams = teamSnapshot.data ?? const <Team>[];

            if (employees.isEmpty) {
              return const Center(
                  child: Padding(
                      padding: EdgeInsets.all(24),
                      child: Text(
                          'No employees yet. Share an invite code to get started.')));
            }

            final active = employees.where((e) => !e.archived).toList();
            final archived = employees.where((e) => e.archived).toList();

            return ListView(
              padding: const EdgeInsets.all(16),
              children: [
                for (final employee in active) _employeeCard(employee, teams),
                if (archived.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  ExpansionTile(
                    title: Text(
                      'Archived (${archived.length})',
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          color: Theme.of(context).colorScheme.outline),
                    ),
                    tilePadding: const EdgeInsets.symmetric(horizontal: 4),
                    childrenPadding: EdgeInsets.zero,
                    children: [
                      for (final employee in archived) _archivedTile(employee)
                    ],
                  ),
                ],
              ],
            );
          },
        );
      },
    );
  }
}

/// date-of-birth + guardian-contact fields for one employee, shown inside
/// the Employees tab's expandable "Contract info" section — lets the owner
/// fill this in on an employee's behalf (existing staff, or a birthdate the
/// employee hasn't self-entered via their own "My Info" section in Employee
/// Settings). Guardian contact stays owner-only (see firestore.rules) even
/// though date_of_birth itself is self-editable now — see EmployeeProfile's
/// own doc comments for why those two fields are treated differently.
class _ContractInfoFields extends StatefulWidget {
  const _ContractInfoFields({required this.employee});

  final EmployeeProfile employee;

  @override
  State<_ContractInfoFields> createState() => _ContractInfoFieldsState();
}

class _ContractInfoFieldsState extends State<_ContractInfoFields> {
  late final _guardianNameController =
      TextEditingController(text: widget.employee.guardianName);
  late final _guardianEmailController =
      TextEditingController(text: widget.employee.guardianEmail);
  late final _guardianPhoneController =
      TextEditingController(text: widget.employee.guardianPhone);

  @override
  void dispose() {
    _guardianNameController.dispose();
    _guardianEmailController.dispose();
    _guardianPhoneController.dispose();
    super.dispose();
  }

  Future<void> _pickDateOfBirth() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: widget.employee.dateOfBirth ?? DateTime(now.year - 30, now.month, now.day),
      firstDate: DateTime(now.year - 100),
      lastDate: now,
    );
    if (picked != null) {
      await EmployeeProfileService.setDateOfBirth(widget.employee.employeeId, picked);
    }
  }

  bool _looksLikeEmail(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty || trimmed.contains(' ')) return false;
    final parts = trimmed.split('@');
    if (parts.length != 2) return false;
    if (parts.first.isEmpty || parts.last.isEmpty) return false;
    if (!parts.last.contains('.')) return false;
    return true;
  }

  /// this section saves per-field on Enter (no Form/submit button), so
  /// there's no single validate() gate the way the other guardian-email
  /// entry points have — validate inline instead, and refuse to persist a
  /// malformed address (this is exactly how the guardian-link send feature
  /// broke silently for one employee: "maryvnewton@gmail" was saved with no
  /// format check anywhere, and only surfaced as a failure when the owner
  /// tried to actually email it).
  void _saveGuardianEmail(String value) {
    final trimmed = value.trim();
    if (trimmed.isNotEmpty && !_looksLikeEmail(trimmed)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Enter a valid email address for the parent/guardian.")),
      );
      return;
    }
    EmployeeProfileService.setGuardianContact(widget.employee.employeeId, email: value);
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkWell(
          onTap: _pickDateOfBirth,
          child: InputDecorator(
            decoration: const InputDecoration(
                labelText: 'Date of birth', border: OutlineInputBorder()),
            child: Text(
              widget.employee.dateOfBirth == null
                  ? 'Not set'
                  : '${widget.employee.dateOfBirth!.month}/${widget.employee.dateOfBirth!.day}/${widget.employee.dateOfBirth!.year}'
                      '${widget.employee.isMinor ? ' (minor)' : ''}',
            ),
          ),
        ),
        if (widget.employee.isMinor) ...[
          const SizedBox(height: 8),
          TextFormField(
            controller: _guardianNameController,
            decoration: const InputDecoration(
                labelText: "Parent/guardian's name", border: OutlineInputBorder()),
            onFieldSubmitted: (value) => EmployeeProfileService.setGuardianContact(
                widget.employee.employeeId, name: value),
          ),
          const SizedBox(height: 8),
          TextFormField(
            controller: _guardianEmailController,
            decoration: const InputDecoration(
                labelText: "Parent/guardian's email", border: OutlineInputBorder()),
            keyboardType: TextInputType.emailAddress,
            onFieldSubmitted: _saveGuardianEmail,
          ),
          const SizedBox(height: 8),
          TextFormField(
            controller: _guardianPhoneController,
            decoration: const InputDecoration(
                labelText: "Parent/guardian's phone", border: OutlineInputBorder()),
            keyboardType: TextInputType.phone,
            onFieldSubmitted: (value) => EmployeeProfileService.setGuardianContact(
                widget.employee.employeeId, phone: value),
          ),
        ],
      ],
    );
  }
}

/// address + allergy fields for one employee, shown inside the Employees
/// tab's expandable "Personal & emergency info" section — lets the owner
/// see (and, in a pinch, correct or fill in) what an employee entered via
/// their own "My Info" section, without needing to ask them directly.
class _PersonalInfoFields extends StatefulWidget {
  const _PersonalInfoFields({required this.employee});

  final EmployeeProfile employee;

  @override
  State<_PersonalInfoFields> createState() => _PersonalInfoFieldsState();
}

class _PersonalInfoFieldsState extends State<_PersonalInfoFields> {
  late final _addressController =
      TextEditingController(text: widget.employee.address);
  late final _foodAllergiesController =
      TextEditingController(text: widget.employee.foodAllergies);
  late final _medicationAllergiesController =
      TextEditingController(text: widget.employee.medicationAllergies);
  late final _environmentalAllergiesController =
      TextEditingController(text: widget.employee.environmentalAllergies);

  @override
  void dispose() {
    _addressController.dispose();
    _foodAllergiesController.dispose();
    _medicationAllergiesController.dispose();
    _environmentalAllergiesController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextFormField(
          controller: _addressController,
          decoration: const InputDecoration(
              labelText: 'Address', border: OutlineInputBorder()),
          onFieldSubmitted: (value) => EmployeeProfileService.updatePersonalInfo(
              widget.employee.employeeId, address: value),
        ),
        const SizedBox(height: 8),
        TextFormField(
          controller: _foodAllergiesController,
          decoration: const InputDecoration(
              labelText: 'Food allergies', border: OutlineInputBorder()),
          onFieldSubmitted: (value) => EmployeeProfileService.updatePersonalInfo(
              widget.employee.employeeId, foodAllergies: value),
        ),
        const SizedBox(height: 8),
        TextFormField(
          controller: _medicationAllergiesController,
          decoration: const InputDecoration(
              labelText: 'Medication allergies', border: OutlineInputBorder()),
          onFieldSubmitted: (value) => EmployeeProfileService.updatePersonalInfo(
              widget.employee.employeeId, medicationAllergies: value),
        ),
        const SizedBox(height: 8),
        TextFormField(
          controller: _environmentalAllergiesController,
          decoration: const InputDecoration(
              labelText: 'Environmental allergies', border: OutlineInputBorder()),
          onFieldSubmitted: (value) => EmployeeProfileService.updatePersonalInfo(
              widget.employee.employeeId, environmentalAllergies: value),
        ),
      ],
    );
  }
}

class _TeamsTab extends StatefulWidget {
  const _TeamsTab();

  @override
  State<_TeamsTab> createState() => _TeamsTabState();
}

class _TeamsTabState extends State<_TeamsTab> {
  final _newTeamController = TextEditingController();
  bool _isSaving = false;

  @override
  void dispose() {
    _newTeamController.dispose();
    super.dispose();
  }

  Future<void> _createTeam() async {
    final name = _newTeamController.text.trim();
    if (name.isEmpty) return;
    setState(() => _isSaving = true);
    try {
      await TeamService.createTeam(name);
      _newTeamController.clear();
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$error')));
      }
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  Future<void> _renameTeam(Team team) async {
    final controller = TextEditingController(text: team.name);
    final newName = await showAppDialog<String>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Rename team'),
        content: TextField(
            controller: controller,
            decoration: const InputDecoration(border: OutlineInputBorder())),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.of(context).pop(controller.text),
              child: const Text('Save')),
        ],
      ),
    );
    if (newName == null || newName.trim().isEmpty) return;
    await TeamService.renameTeam(team.id, newName);
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _newTeamController,
                    decoration: const InputDecoration(
                        labelText: 'New team name',
                        border: OutlineInputBorder()),
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton(
                  onPressed: _isSaving ? null : _createTeam,
                  child: const Text('Create'),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        StreamBuilder<List<Team>>(
          stream: TeamService.watchAllTeams(),
          builder: (context, snapshot) {
            final teams = snapshot.data ?? const <Team>[];
            if (teams.isEmpty) {
              return const Padding(
                  padding: EdgeInsets.all(12), child: Text('No teams yet.'));
            }
            return Column(
              children: [
                for (final team in teams)
                  Card(
                    margin: const EdgeInsets.only(bottom: 8),
                    child: ListTile(
                      title: Text(team.name),
                      trailing: IconButton(
                        icon: const Icon(Icons.edit_outlined),
                        onPressed: () => _renameTeam(team),
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ],
    );
  }
}

class _InviteCodesTab extends StatefulWidget {
  const _InviteCodesTab();

  @override
  State<_InviteCodesTab> createState() => _InviteCodesTabState();
}

class _InviteCodesTabState extends State<_InviteCodesTab> {
  final _codeController = TextEditingController();
  final _labelController = TextEditingController();
  bool _isSaving = false;

  @override
  void dispose() {
    _codeController.dispose();
    _labelController.dispose();
    super.dispose();
  }

  Future<void> _generate() async {
    if (_codeController.text.trim().isEmpty) return;
    setState(() => _isSaving = true);
    try {
      await InviteCodeService.generate(_codeController.text,
          label: _labelController.text);
      _codeController.clear();
      _labelController.clear();
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$error')));
      }
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  Future<void> _confirmDelete(InviteCode code) async {
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Delete Invite Code'),
        content: Text(
          "Delete ${code.code}? This can't be undone and the code will stop working immediately.",
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Delete')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    try {
      await InviteCodeService.deleteCode(code.code);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$error')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: _codeController,
                  textCapitalization: TextCapitalization.characters,
                  decoration: const InputDecoration(
                      labelText: 'Code (e.g. CREW2026)',
                      border: OutlineInputBorder()),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _labelController,
                  decoration: const InputDecoration(
                      labelText: 'Label (optional)',
                      border: OutlineInputBorder()),
                ),
                const SizedBox(height: 10),
                FilledButton(
                  onPressed: _isSaving ? null : _generate,
                  child: const Text('Generate code'),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        StreamBuilder<List<InviteCode>>(
          stream: InviteCodeService.watchAll(),
          builder: (context, snapshot) {
            final codes = snapshot.data ?? const <InviteCode>[];
            if (codes.isEmpty) {
              return const Padding(
                  padding: EdgeInsets.all(12),
                  child: Text('No invite codes yet.'));
            }
            return Column(
              children: [
                for (final code in codes)
                  Card(
                    margin: const EdgeInsets.only(bottom: 8),
                    child: ListTile(
                      title: Text(code.code),
                      subtitle:
                          Text(code.label.isEmpty ? 'No label' : code.label),
                      trailing: IconButton(
                        icon: const Icon(Icons.delete_outline),
                        tooltip: 'Delete invite code',
                        onPressed: () => _confirmDelete(code),
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ],
    );
  }
}

class _JobCompletionsTab extends StatelessWidget {
  const _JobCompletionsTab({required this.role, this.authToken});

  final String role;
  final String? authToken;

  void _viewInAppointments(BuildContext context, String workId) {
    Navigator.pushNamed(
      context,
      AppRouter.appointments,
      arguments: {'role': role, 'authToken': authToken, 'highlightId': workId},
    );
  }

  void _viewInvoice(BuildContext context, String invoiceId) {
    Navigator.pushNamed(
      context,
      AppRouter.invoices,
      arguments: {
        'role': role,
        'authToken': authToken,
        'highlightId': invoiceId
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<JobCompletionForm>>(
      stream: JobCompletionService.watchAllForms(),
      builder: (context, formsSnapshot) {
        final forms = formsSnapshot.data ?? const <JobCompletionForm>[];
        if (forms.isEmpty) {
          return const Padding(
            padding: EdgeInsets.all(16),
            child: Text('No job completion reports submitted yet.'),
          );
        }

        return StreamBuilder<List<ScheduledWork>>(
          stream: ScheduledWorkService.watchScheduledWork(role: 'owner'),
          builder: (context, jobsSnapshot) {
            final jobsById = {
              for (final job in jobsSnapshot.data ?? const <ScheduledWork>[])
                job.id: job,
            };

            return StreamBuilder<List<ClientProfile>>(
              stream: ClientProfileService.watchAllProfiles(),
              builder: (context, clientsSnapshot) {
                final clients = clientsSnapshot.data ?? const <ClientProfile>[];

                return StreamBuilder<List<EmployeeProfile>>(
                  stream: EmployeeProfileService.watchAllProfiles(),
                  builder: (context, employeesSnapshot) {
                    final employeesById = {
                      for (final employee in employeesSnapshot.data ??
                          const <EmployeeProfile>[])
                        employee.employeeId: employee,
                    };

                    return ListView(
                      padding: const EdgeInsets.all(16),
                      children: [
                        for (final form in forms)
                          Builder(builder: (context) {
                            final job = jobsById[form.workId];
                            final descriptor = job == null
                                ? 'Job ${form.workId}'
                                : '${ClientProfileService.displayNameFor(clients, job.clientId)} — Est #${job.estimateNumber}';
                            final submittedByArchived =
                                employeesById[form.submittedByEmployeeId]
                                        ?.archived ??
                                    false;

                            return Card(
                              margin: const EdgeInsets.only(bottom: 10),
                              child: Padding(
                                padding: const EdgeInsets.all(12),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(descriptor,
                                        style: const TextStyle(
                                            fontWeight: FontWeight.w700)),
                                    const SizedBox(height: 4),
                                    if (job != null)
                                      Text(
                                          'Scheduled: ${DateFormat('MMM d, yyyy').format(job.scheduledDate)}'),
                                    Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                            'Submitted by: ${form.submittedByName}'),
                                        if (submittedByArchived) ...[
                                          const SizedBox(width: 6),
                                          const ArchivedBadge(),
                                        ],
                                      ],
                                    ),
                                    Text(
                                        '${DateFormat('MMM d, h:mm a').format(form.startTime)} – ${DateFormat('h:mm a').format(form.endTime)}'),
                                    if (form.notes.isNotEmpty)
                                      Text('Notes: ${form.notes}'),
                                    if (form.beforePhotoUrls.isNotEmpty ||
                                        form.afterPhotoUrls.isNotEmpty) ...[
                                      const SizedBox(height: 8),
                                      Wrap(
                                        spacing: 6,
                                        runSpacing: 6,
                                        children: [
                                          for (final url in [
                                            ...form.beforePhotoUrls,
                                            ...form.afterPhotoUrls
                                          ])
                                            ClipRRect(
                                              borderRadius:
                                                  BorderRadius.circular(6),
                                              child: Image.network(url,
                                                  width: 56,
                                                  height: 56,
                                                  fit: BoxFit.cover),
                                            ),
                                        ],
                                      ),
                                    ],
                                    const SizedBox(height: 10),
                                    Wrap(
                                      spacing: 8,
                                      runSpacing: 8,
                                      children: [
                                        OutlinedButton.icon(
                                          onPressed: () => _viewInAppointments(
                                              context, form.workId),
                                          icon: const Icon(Icons.event_outlined,
                                              size: 16),
                                          label: const Text(
                                              'View in Appointments'),
                                        ),
                                        if (job?.invoiceId != null)
                                          OutlinedButton.icon(
                                            onPressed: () => _viewInvoice(
                                                context, job!.invoiceId!),
                                            icon: const Icon(
                                                Icons.receipt_long_outlined,
                                                size: 16),
                                            label: const Text('View Invoice'),
                                          ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            );
                          }),
                      ],
                    );
                  },
                );
              },
            );
          },
        );
      },
    );
  }
}

class _TimeEntriesTab extends StatelessWidget {
  const _TimeEntriesTab();

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final startOfRange = now.subtract(const Duration(days: 30));
    final format = DateFormat('yyyy-MM-dd');

    return StreamBuilder<List<EmployeeProfile>>(
      stream: EmployeeProfileService.watchAllProfiles(),
      builder: (context, employeeSnapshot) {
        final employees = {
          for (final employee
              in employeeSnapshot.data ?? const <EmployeeProfile>[])
            employee.employeeId: employee,
        };

        return StreamBuilder<List<TimeEntry>>(
          stream: TimeEntryService.watchEntriesInRange(
              format.format(startOfRange), format.format(now)),
          builder: (context, snapshot) {
            final entries = snapshot.data ?? const <TimeEntry>[];
            if (entries.isEmpty) {
              return const Padding(
                  padding: EdgeInsets.all(16),
                  child: Text('No time entries in the last 30 days.'));
            }

            final exportRows = <List<Object?>>[
              [
                'Employee',
                'Date',
                'Clock In',
                'Clock Out',
                'Hours',
                'Rate',
                'Payout',
                'Notes',
                'Paid'
              ],
              for (final entry in entries)
                [
                  employees[entry.employeeId]?.fullName ?? entry.employeeId,
                  entry.date,
                  entry.clockInAt,
                  entry.clockOutAt,
                  ReportingService.hoursForEntry(entry),
                  ReportingService.effectiveRateForEntry(
                      entry, employees[entry.employeeId]),
                  ReportingService.payoutForEntry(
                      entry, employees[entry.employeeId]),
                  entry.notes,
                  entry.isPaid ? 'Yes' : 'No',
                ],
            ];

            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                  child: ExportButtons(
                      rows: exportRows, fileNamePrefix: 'time_entries'),
                ),
                Expanded(
                  child: ListView.builder(
                    padding: const EdgeInsets.all(16),
                    itemCount: entries.length,
                    itemBuilder: (context, index) {
                      final entry = entries[index];
                      final employee = employees[entry.employeeId];
                      final subtitleLines = [
                        '${entry.date} · ${entry.clockInAt == null ? '—' : DateFormat('h:mm a').format(entry.clockInAt!)}'
                            ' – ${entry.clockOutAt == null ? 'in progress' : DateFormat('h:mm a').format(entry.clockOutAt!)}',
                        formatEntryPay(entry, employee),
                        if (entry.notes.isNotEmpty) entry.notes,
                      ];

                      return Card(
                        margin: const EdgeInsets.only(bottom: 8),
                        child: ListTile(
                          onTap: () => showAppDialog<void>(
                            context: context,
                            builder: (_) => _EditTimeEntryDialog(
                                entry: entry, employee: employee),
                          ),
                          title: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Flexible(
                                  child: Text(
                                      employee?.fullName ?? entry.employeeId)),
                              if (employee?.archived ?? false) ...[
                                const SizedBox(width: 6),
                                const ArchivedBadge(),
                              ],
                            ],
                          ),
                          subtitle: Text(subtitleLines.join('\n')),
                          isThreeLine: subtitleLines.length > 1,
                          trailing: entry.isPaid
                              ? const Chip(
                                  avatar: Icon(Icons.check_circle,
                                      size: 16, color: Colors.green),
                                  label: Text('Paid'),
                                  visualDensity: VisualDensity.compact,
                                )
                              : null,
                        ),
                      );
                    },
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }
}

class _EditTimeEntryDialog extends StatefulWidget {
  const _EditTimeEntryDialog({required this.entry, required this.employee});

  final TimeEntry entry;
  final EmployeeProfile? employee;

  @override
  State<_EditTimeEntryDialog> createState() => _EditTimeEntryDialogState();
}

class _EditTimeEntryDialogState extends State<_EditTimeEntryDialog> {
  late TimeOfDay? _clockIn = widget.entry.clockInAt == null
      ? null
      : TimeOfDay.fromDateTime(widget.entry.clockInAt!);
  late TimeOfDay? _clockOut = widget.entry.clockOutAt == null
      ? null
      : TimeOfDay.fromDateTime(widget.entry.clockOutAt!);
  late final _wageController = TextEditingController(
      text: widget.entry.wageOverride?.toStringAsFixed(2) ?? '');
  late final _notesController = TextEditingController(text: widget.entry.notes);
  late bool _isPaid = widget.entry.isPaid;
  bool _isSaving = false;

  @override
  void dispose() {
    _wageController.dispose();
    _notesController.dispose();
    super.dispose();
  }

  DateTime? _dateTimeFor(TimeOfDay? time) {
    if (time == null) return null;
    final date = DateTime.tryParse(widget.entry.date) ?? DateTime.now();
    return DateTime(date.year, date.month, date.day, time.hour, time.minute);
  }

  Future<void> _pickTime({required bool isClockIn}) async {
    final initial = (isClockIn ? _clockIn : _clockOut) ?? TimeOfDay.now();
    final picked = await showTimePicker(context: context, initialTime: initial);
    if (picked == null) return;
    setState(() {
      if (isClockIn) {
        _clockIn = picked;
      } else {
        _clockOut = picked;
      }
    });
  }

  Future<void> _save() async {
    setState(() => _isSaving = true);
    try {
      await TimeEntryService.updateEntry(
        id: widget.entry.id,
        clockInAt: _dateTimeFor(_clockIn),
        clockOutAt: _dateTimeFor(_clockOut),
        wageOverride: double.tryParse(_wageController.text.trim()),
        notes: _notesController.text,
        isPaid: _isPaid,
      );
      if (!mounted) return;
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Shift updated.')),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to update shift: $error')),
      );
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final defaultRate = widget.employee?.hourlyRate;
    return AlertDialog(
      title: Text(
          'Edit Shift — ${widget.employee?.fullName ?? widget.entry.employeeId}, ${widget.entry.date}'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Clock in'),
              subtitle: Text(_clockIn?.format(context) ?? '—'),
              trailing: TextButton(
                  onPressed: () => _pickTime(isClockIn: true),
                  child: const Text('Edit')),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Clock out'),
              subtitle: Text(_clockOut?.format(context) ?? '—'),
              trailing: TextButton(
                  onPressed: () => _pickTime(isClockIn: false),
                  child: const Text('Edit')),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _wageController,
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(
                labelText: 'Hourly wage override',
                border: const OutlineInputBorder(),
                hintText: defaultRate == null
                    ? 'Leave blank — no default rate set'
                    : 'Leave blank to use \$${defaultRate.toStringAsFixed(2)}/hr',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _notesController,
              minLines: 2,
              maxLines: 4,
              decoration: const InputDecoration(
                  labelText: 'Notes', border: OutlineInputBorder()),
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: _isPaid,
              onChanged: (value) => setState(() => _isPaid = value ?? false),
              title: const Text('Paid'),
              controlAffinity: ListTileControlAffinity.leading,
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
            onPressed: _isSaving ? null : () => Navigator.of(context).pop(),
            child: const Text('Cancel')),
        FilledButton(
          onPressed: _isSaving ? null : _save,
          child: _isSaving
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2))
              : const Text('Save'),
        ),
      ],
    );
  }
}

/// owner-only roster view of every employee's employment contract, merged
/// client-side from three streams (employees, contracts, amendments) — same
/// "one stream, split client-side" approach the archiving feature uses.
class _ContractsTab extends StatefulWidget {
  const _ContractsTab({required this.authToken});

  final String? authToken;

  @override
  State<_ContractsTab> createState() => _ContractsTabState();
}

class _ContractsTabState extends State<_ContractsTab> {
  /// isMinor silently defaults to "adult" when dateOfBirth is unset — ask
  /// explicitly instead of letting that happen without anyone noticing.
  /// Returns false if the owner backed out or a minor has no guardian email;
  /// otherwise [onDecided] gets the override (null when a birth date is on file).
  Future<bool> _resolveMinorStatus(
      EmployeeProfile employee, void Function(bool? isMinorOverride) onDecided) async {
    bool? isMinorOverride;
    if (employee.dateOfBirth == null) {
      isMinorOverride = await showAppDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => AlertDialog(
          title: const Text('Adult or minor?'),
          content: Text(
            'No birth date is on file for ${employee.fullName}. Is ${employee.firstName.isEmpty ? 'this employee' : employee.firstName} '
            'an adult (18+) or a minor? This determines whether a parent/guardian needs to co-sign.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Adult'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Minor'),
            ),
          ],
        ),
      );
      if (isMinorOverride == null) return false; // dialog dismissed without a choice
      if (isMinorOverride == true && employee.guardianEmail.trim().isEmpty) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
              content: Text(
                  'Add a guardian email in Contract Info before issuing a contract to a minor.')));
        }
        return false;
      }
    }
    onDecided(isMinorOverride);
    return true;
  }

  Future<void> _issueContract(EmployeeProfile employee) async {
    bool? isMinorOverride;
    if (!await _resolveMinorStatus(employee, (value) => isMinorOverride = value)) return;

    try {
      await ContractService.issueContract(
        employee: employee,
        issuedBy: 'owner',
        isMinorOverride: isMinorOverride,
      );
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Contract issued for ${employee.fullName}.')));
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$error')));
      }
    }
  }

  void _viewContract(EmployeeProfile employee) {
    Navigator.pushNamed(
      context,
      AppRouter.contractDetail,
      arguments: {
        'role': 'owner',
        'authToken': widget.authToken,
        'employeeId': employee.employeeId,
      },
    );
  }

  Future<void> _uploadPaperContract(EmployeeProfile employee) async {
    final asPdf = await showAppDialog<bool>(
      context: context,
      builder: (_) => SimpleDialog(
        title: const Text('Upload signed contract'),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Row(children: [
              Icon(Icons.photo_camera_outlined),
              SizedBox(width: 12),
              Text('Photo (camera or gallery)'),
            ]),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Row(children: [
              Icon(Icons.picture_as_pdf_outlined),
              SizedBox(width: 12),
              Text('PDF file'),
            ]),
          ),
        ],
      ),
    );
    if (asPdf == null) return;

    try {
      final url = asPdf
          ? await ContractUploadService.pickAndUploadPaperContractPdf(
              employeeId: employee.employeeId)
          : await ContractUploadService.pickAndUploadPaperContract(
              employeeId: employee.employeeId);
      if (url == null) return;
      await ContractService.recordUploadedContract(
        employeeId: employee.employeeId,
        url: url,
        uploadedBy: 'owner',
      );
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('Signed contract uploaded.')));
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Upload failed: $error')));
      }
    }
  }

  /// owner action: withdraw the contract entirely (it and any amendments
  /// are deleted); "Issue contract" or an upload can replace it later
  Future<void> _cancelContract(EmployeeProfile employee, EmploymentContract contract) async {
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Cancel Contract'),
        content: Text(
          "Cancel ${employee.fullName}'s contract? It and any amendments on it are deleted"
          '${contract.employeeSignature != null || contract.guardianSignature != null ? ', including the signatures already on it' : ''}'
          ". This can't be undone — you can issue or upload a new one afterward.",
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(context).pop(false), child: const Text('Keep')),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: FilledButton.styleFrom(backgroundColor: Theme.of(context).colorScheme.error),
            child: const Text('Cancel contract'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    try {
      await ContractService.deleteContract(employee.employeeId);
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text("${employee.fullName}'s contract cancelled.")));
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$error')));
      }
    }
  }

  /// owner action: replace the contract with a fresh, unsigned copy of the
  /// current template and the employee's current DOB/guardian info
  Future<void> _resendContract(EmployeeProfile employee, EmploymentContract contract) async {
    final hasSignatures =
        contract.employeeSignature != null || contract.guardianSignature != null;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Re-send Contract'),
        content: Text(
          "Replace ${employee.fullName}'s contract with a fresh copy of the current template? "
          '${hasSignatures ? 'The signatures already on it are removed and they' : 'They'} '
          'will need to sign again${contract.guardianRequired || employee.isMinor ? ', and so will their guardian' : ''}. '
          'Any amendments on the old contract are deleted.',
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancel')),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Re-send'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    bool? isMinorOverride;
    if (!await _resolveMinorStatus(employee, (value) => isMinorOverride = value)) return;

    try {
      await ContractService.issueContract(
        employee: employee,
        issuedBy: 'owner',
        isMinorOverride: isMinorOverride,
        replaceExisting: true,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text('A new contract was issued to ${employee.fullName} to sign.')));
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$error')));
      }
    }
  }

  Future<void> _sendGuardianLink(String recordId) async {
    final token = await FirebaseAuth.instance.currentUser?.getIdToken();
    if (token == null) return;
    try {
      await ContractApiService.sendGuardianLink(recordId: recordId, authToken: token);
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('Link sent to the guardian.')));
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Failed to send link: $error')));
      }
    }
  }

  Future<void> _draftAmendment(EmploymentContract contract) async {
    final draft = await showAppDialog<_AmendmentDraft>(
      context: context,
      builder: (_) => _DraftAmendmentDialog(contract: contract),
    );
    if (draft == null) return;
    try {
      await ContractAmendmentService.draftAmendment(
        contract: contract,
        changedSections: draft.sections,
        fullContentSnapshot: draft.fullContent,
        isMinorAtSigning: contract.isMinorAtSigning,
        guardianRequired: contract.guardianRequired,
        guardianName: contract.guardianName,
        guardianEmail: contract.guardianEmail,
        guardianPhone: contract.guardianPhone,
        createdBy: 'owner',
      );
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('Amendment drafted.')));
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$error')));
      }
    }
  }

  Future<void> _applyAmendment(ContractAmendment amendment) async {
    try {
      await ContractAmendmentService.applyAmendmentToContract(amendment);
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('Amendment applied.')));
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$error')));
      }
    }
  }

  String _amendmentStatusLabel(String status) {
    return status == AmendmentStatus.pendingGuardianInitial
        ? 'awaiting guardian initial'
        : 'awaiting employee initial';
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<EmployeeProfile>>(
      stream: EmployeeProfileService.watchAllProfiles(),
      builder: (context, employeeSnapshot) {
        final employees = (employeeSnapshot.data ?? const <EmployeeProfile>[])
            .where((e) => !e.archived)
            .toList()
          ..sort((a, b) => a.fullName.toLowerCase().compareTo(b.fullName.toLowerCase()));

        return StreamBuilder<List<EmploymentContract>>(
          stream: ContractService.watchAllContracts(),
          builder: (context, contractSnapshot) {
            final contractsByEmployee = <String, EmploymentContract>{
              for (final c in contractSnapshot.data ?? const <EmploymentContract>[])
                c.employeeId: c,
            };

            return StreamBuilder<List<ContractAmendment>>(
              stream: ContractAmendmentService.watchAllAmendments(),
              builder: (context, amendmentSnapshot) {
                final allAmendments = amendmentSnapshot.data ?? const <ContractAmendment>[];
                final pendingByEmployee = <String, ContractAmendment>{};
                final appliableByEmployee = <String, ContractAmendment>{};
                for (final amendment in allAmendments) {
                  if (!amendment.isFullyInitialed) {
                    final existing = pendingByEmployee[amendment.employeeId];
                    if (existing == null || amendment.createdAt.isAfter(existing.createdAt)) {
                      pendingByEmployee[amendment.employeeId] = amendment;
                    }
                    continue;
                  }
                  final contract = contractsByEmployee[amendment.employeeId];
                  if (contract != null && contract.contractVersion < amendment.version) {
                    appliableByEmployee[amendment.employeeId] = amendment;
                  }
                }

                if (employees.isEmpty) {
                  return const Center(
                      child: Padding(
                          padding: EdgeInsets.all(24), child: Text('No employees yet.')));
                }

                return ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    for (final employee in employees)
                      _contractCard(
                        employee,
                        contractsByEmployee[employee.employeeId],
                        pendingByEmployee[employee.employeeId],
                        appliableByEmployee[employee.employeeId],
                      ),
                  ],
                );
              },
            );
          },
        );
      },
    );
  }

  Widget _contractCard(
    EmployeeProfile employee,
    EmploymentContract? contract,
    ContractAmendment? pendingAmendment,
    ContractAmendment? appliableAmendment,
  ) {
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                    child: Text(employee.fullName,
                        style: const TextStyle(fontWeight: FontWeight.w700))),
                ContractStatusBadge(employeeId: employee.employeeId),
              ],
            ),
            if (employee.isMinor)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  employee.guardianEmail.isEmpty
                      ? 'Minor — no guardian email on file'
                      : 'Minor — guardian: ${employee.guardianEmail}',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                if (contract == null)
                  FilledButton(
                      onPressed: () => _issueContract(employee),
                      child: const Text('Issue contract'))
                else ...[
                  OutlinedButton(
                      onPressed: () => _viewContract(employee),
                      child: const Text('View / Download')),
                  if (contract.guardianRequired &&
                      contract.guardianSignature == null &&
                      contract.guardianEmail.isNotEmpty)
                    OutlinedButton(
                      onPressed: () => _sendGuardianLink(contract.id),
                      child: Text(contract.guardianSignTokenSentAt == null
                          ? 'Send guardian link'
                          : 'Resend guardian link'),
                    ),
                  if (contract.isFullySigned &&
                      pendingAmendment == null &&
                      appliableAmendment == null)
                    OutlinedButton(
                        onPressed: () => _draftAmendment(contract),
                        child: const Text('Draft amendment')),
                  OutlinedButton(
                      onPressed: () => _resendContract(employee, contract),
                      child: const Text('Re-send contract')),
                  TextButton(
                    onPressed: () => _cancelContract(employee, contract),
                    style: TextButton.styleFrom(foregroundColor: Theme.of(context).colorScheme.error),
                    child: const Text('Cancel contract'),
                  ),
                ],
                TextButton(
                    onPressed: () => _uploadPaperContract(employee),
                    child: Text(contract == null
                        ? 'Upload signed contract'
                        : 'Replace with uploaded file')),
              ],
            ),
            if (pendingAmendment != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  'Amendment pending: ${_amendmentStatusLabel(pendingAmendment.status)}',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            if (appliableAmendment != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Row(
                  children: [
                    Expanded(
                      child: Text('Amendment fully initialed — ready to apply.',
                          style: Theme.of(context).textTheme.bodySmall),
                    ),
                    TextButton(
                        onPressed: () => _applyAmendment(appliableAmendment),
                        child: const Text('Apply')),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _AmendmentDraft {
  const _AmendmentDraft({required this.sections, required this.fullContent});
  final List<AmendmentChangedSection> sections;
  final String fullContent;
}

class _ChangedSectionRow {
  final headingController = TextEditingController();
  final previousController = TextEditingController();
  final newController = TextEditingController();

  void dispose() {
    headingController.dispose();
    previousController.dispose();
    newController.dispose();
  }
}

/// owner dialog for drafting a contract amendment — changed sections are
/// entered manually (per the approved plan's decision, no auto-diff engine).
class _DraftAmendmentDialog extends StatefulWidget {
  const _DraftAmendmentDialog({required this.contract});

  final EmploymentContract contract;

  @override
  State<_DraftAmendmentDialog> createState() => _DraftAmendmentDialogState();
}

class _DraftAmendmentDialogState extends State<_DraftAmendmentDialog> {
  late final _fullContentController = TextEditingController(text: widget.contract.content);
  final List<_ChangedSectionRow> _rows = [_ChangedSectionRow()];
  String? _error;

  @override
  void dispose() {
    _fullContentController.dispose();
    for (final row in _rows) {
      row.dispose();
    }
    super.dispose();
  }

  void _addRow() => setState(() => _rows.add(_ChangedSectionRow()));

  void _submit() {
    final sections = <AmendmentChangedSection>[];
    for (final row in _rows) {
      final heading = row.headingController.text.trim();
      final newText = row.newController.text.trim();
      if (heading.isEmpty || newText.isEmpty) continue;
      sections.add(AmendmentChangedSection(
        sectionHeading: heading,
        previousText: row.previousController.text.trim(),
        newText: newText,
      ));
    }
    if (sections.isEmpty) {
      setState(() => _error = 'Describe at least one changed section.');
      return;
    }
    if (_fullContentController.text.trim().isEmpty) {
      setState(() => _error = 'The full updated contract text is required.');
      return;
    }
    Navigator.of(context)
        .pop(_AmendmentDraft(sections: sections, fullContent: _fullContentController.text));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Draft Amendment'),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('What changed', style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: 8),
              for (final row in _rows) ...[
                TextField(
                  controller: row.headingController,
                  decoration:
                      const InputDecoration(labelText: 'Section', border: OutlineInputBorder()),
                ),
                const SizedBox(height: 6),
                TextField(
                  controller: row.previousController,
                  maxLines: 2,
                  decoration: const InputDecoration(
                      labelText: 'Previous text (optional)', border: OutlineInputBorder()),
                ),
                const SizedBox(height: 6),
                TextField(
                  controller: row.newController,
                  maxLines: 2,
                  decoration:
                      const InputDecoration(labelText: 'New text', border: OutlineInputBorder()),
                ),
                const SizedBox(height: 12),
              ],
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: _addRow,
                  icon: const Icon(Icons.add),
                  label: const Text('Add another changed section'),
                ),
              ),
              const SizedBox(height: 12),
              Text('Full updated contract text', style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: 8),
              TextField(
                controller: _fullContentController,
                maxLines: 10,
                decoration: const InputDecoration(border: OutlineInputBorder()),
              ),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(onPressed: _submit, child: const Text('Draft')),
      ],
    );
  }
}
