import 'dart:convert';
import 'dart:io';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../constants.dart';
import '../utils/responsive.dart';
import '../utils/app_toast.dart';

class PrescriptionScreen extends StatefulWidget {
  const PrescriptionScreen({super.key});
  @override
  State<PrescriptionScreen> createState() => _PrescriptionScreenState();
}

class _PrescriptionScreenState extends State<PrescriptionScreen> {
  List<dynamic> _prescriptions = [];
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _fetchPrescriptions();
  }

  Future<void> _fetchPrescriptions() async {
    final prefs = await SharedPreferences.getInstance();
    final int? userId = prefs.getInt('user_id');
    if (userId == null) return;

    try {
      final response = await http.get(Uri.parse('$backendUrl/api/prescriptions/$userId'));
      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        if (mounted) {
          setState(() {
            _prescriptions = data['prescriptions'] ?? [];
            _isLoading = false;
          });
        }
      } else {
        if (mounted) setState(() => _isLoading = false);
      }
    } catch (e) {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  void _showAddPrescriptionDialog() {
    final diagnosisController = TextEditingController();
    final medicineController = TextEditingController();
    final dosageController = TextEditingController();
    final notesController = TextEditingController();
    DateTime? selectedDate;
    File? selectedImage;
    bool isSaving = false;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setStateDialog) {
            return AlertDialog(
              backgroundColor: Colors.white,
              surfaceTintColor: Colors.transparent,
              contentPadding: const EdgeInsets.all(0),
              titlePadding: const EdgeInsets.all(0),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              title: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.only(left: 20, right: 12, top: 16, bottom: 12),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text('Add Prescription', style: TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF334155), fontSize: 18)),
                        IconButton(
                          icon: const Icon(Icons.close, color: Color(0xFF94A3B8)),
                          onPressed: isSaving ? null : () => Navigator.pop(context),
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(),
                          splashRadius: 24,
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 1, color: Color(0xFFF1F5F9), thickness: 1),
                ],
              ),
              content: SingleChildScrollView(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _buildSectionHeader('MEDICATION INFO'),
                      _buildDialogField('Diagnosis', diagnosisController, Icons.add, 'e.g. Upper Respiratory Tract...'),
                      _buildDialogField('Prescribed Medicine', medicineController, Icons.medication_outlined, 'e.g. Amoxicillin 500mg'),
                      
                      const SizedBox(height: 12),
                      _buildSectionHeader('SCHEDULE & DETAILS'),
                      _buildDialogField('Dosage Instruction', dosageController, Icons.access_time, 'e.g. 1 tablet 3x a day after meal'),
                      
                      // Date picker
                      const Text('Date Issued', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Color(0xFF0F172A))),
                      const SizedBox(height: 8),
                      InkWell(
                        onTap: () async {
                          final picked = await showDatePicker(
                            context: context,
                            initialDate: DateTime.now(),
                            firstDate: DateTime(2000),
                            lastDate: DateTime.now(),
                          );
                          if (picked != null) {
                            setStateDialog(() => selectedDate = picked);
                          }
                        },
                        child: Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                          decoration: BoxDecoration(
                            border: Border.all(color: const Color(0xFFE2E8F0)),
                            borderRadius: BorderRadius.circular(8),
                            color: const Color(0xFFF8FAFC),
                          ),
                          child: Row(
                            children: [
                              const Icon(Icons.calendar_today, color: Color(0xFF94A3B8), size: 18),
                              const SizedBox(width: 12),
                              Text(
                                selectedDate == null
                                    ? 'dd/mm/yyyy'
                                    : '${selectedDate!.day.toString().padLeft(2, '0')}/${selectedDate!.month.toString().padLeft(2, '0')}/${selectedDate!.year}',
                                style: TextStyle(
                                  color: selectedDate == null ? const Color(0xFF94A3B8) : const Color(0xFF0F172A),
                                  fontSize: 13,
                                ),
                              ),
                              const Spacer(),
                              const Icon(Icons.calendar_month_outlined, color: Color(0xFF0F172A), size: 18),
                            ],
                          ),
                        ),
                      ),
                      
                      const SizedBox(height: 24),
                      _buildSectionHeader('DOCUMENTATION'),
                      _buildDialogField('Notes', notesController, Icons.description_outlined, 'e.g. Complete 7-day course', maxLines: 3),
                      
                      // Prescription Image
                      const Text('Prescription Scan (Optional)', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Color(0xFF0F172A))),
                      const SizedBox(height: 8),
                      GestureDetector(
                        onTap: () async {
                          final picker = ImagePicker();
                          final picked = await picker.pickImage(source: ImageSource.gallery, imageQuality: 70);
                          if (picked != null) {
                            setStateDialog(() => selectedImage = File(picked.path));
                          }
                        },
                        child: CustomPaint(
                          painter: _DashedBorderPainter(color: const Color(0xFFCBD5E1), strokeWidth: 1.5, dashWidth: 6, dashSpace: 4),
                          child: Container(
                            width: double.infinity,
                            height: selectedImage != null ? 140 : 70,
                            padding: const EdgeInsets.all(4),
                            child: selectedImage != null
                                ? ClipRRect(
                                    borderRadius: BorderRadius.circular(8),
                                    child: Image.file(selectedImage!, fit: BoxFit.cover),
                                  )
                                : const Center(
                                    child: Icon(Icons.image_outlined, color: Color(0xFF3B82F6), size: 28),
                                  ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              actionsPadding: const EdgeInsets.all(20),
              actions: [
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: isSaving ? null : () => Navigator.pop(context),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          side: const BorderSide(color: Color(0xFFE2E8F0)),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                          backgroundColor: Colors.white,
                        ),
                        child: const Text('Cancel', style: TextStyle(color: Color(0xFF475569), fontWeight: FontWeight.w600, fontSize: 14)),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: ElevatedButton(
                        onPressed: isSaving ? null : () async {
                          if (medicineController.text.trim().isEmpty) return;
                          setStateDialog(() => isSaving = true);
      
                          final prefs = await SharedPreferences.getInstance();
                          final int? userId = prefs.getInt('user_id');
                          if (userId == null) return;
      
                          try {
                            // 1. Upload image first if one was selected
                            String uploadedFilename = '';
                            if (selectedImage != null) {
                              final imageRequest = http.MultipartRequest('POST', Uri.parse('$backendUrl/api/upload-prescription-image'));
                              imageRequest.files.add(await http.MultipartFile.fromPath('file', selectedImage!.path));
                              final imageRes = await imageRequest.send();
                              if (imageRes.statusCode == 200) {
                                final imageData = jsonDecode(await imageRes.stream.bytesToString());
                                uploadedFilename = imageData['filename'] ?? '';
                              }
                            }
      
                            // 2. Save the prescription
                            final res = await http.post(
                              Uri.parse('$backendUrl/api/prescriptions'),
                              headers: {'Content-Type': 'application/json'},
                              body: jsonEncode({
                                'user_id': userId,
                                'diagnosis': diagnosisController.text.trim(),
                                'prescribed_medicine': medicineController.text.trim(),
                                'dosage_instruction': dosageController.text.trim(),
                                'notes': notesController.text.trim(),
                                'prescription_image': uploadedFilename,
                                'issued_date': selectedDate != null
                                    ? '${selectedDate!.year}-${selectedDate!.month.toString().padLeft(2, '0')}-${selectedDate!.day.toString().padLeft(2, '0')}'
                                    : null,
                              }),
                            );
                            if (res.statusCode == 200 && mounted) {
                              Navigator.pop(context);
                              _fetchPrescriptions();
                              AppToast.showSuccess(
                                context,
                                title: 'Prescription Saved',
                                message: 'Prescription saved successfully!',
                              );
                            }
                          } catch (e) {
                            if (mounted) {
                              AppToast.showError(
                                context,
                                title: 'Save Failed',
                                message: 'Failed to save: $e',
                              );
                            }
                          } finally {
                            setStateDialog(() => isSaving = false);
                          }
                        },
                        style: ElevatedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          backgroundColor: const Color(0xFF2563EB), // Solid blue
                          foregroundColor: Colors.white,
                          elevation: 0,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            if (isSaving)
                              const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                            else
                              const Icon(Icons.check, size: 16, color: Colors.white),
                            const SizedBox(width: 6),
                            const Text('Save', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 14)),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<void> _deletePrescription(int prescriptionId) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete Prescription'),
        content: const Text('Are you sure you want to delete this prescription?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          TextButton(
            onPressed: () => Navigator.pop(context, true), 
            child: const Text('Delete', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );

    if (confirm != true) return;

    try {
      final res = await http.delete(Uri.parse('$backendUrl/api/prescriptions/$prescriptionId'));
      if (res.statusCode == 200 && mounted) {
        _fetchPrescriptions();
        AppToast.showInfo(
          context,
          title: 'Prescription Removed',
          message: 'Prescription deleted from records.',
        );
      }
    } catch (e) {
      if (mounted) {
        AppToast.showError(
          context,
          title: 'Delete Failed',
          message: 'Failed to delete: $e',
        );
      }
    }
  }

  void _showEditPrescriptionDialog(Map<String, dynamic> p) {
    final diagnosisController = TextEditingController(text: p['diagnosis'] ?? '');
    final medicineController = TextEditingController(text: p['prescribed_medicine'] ?? '');
    final dosageController = TextEditingController(text: p['dosage_instruction'] ?? '');
    final notesController = TextEditingController(text: p['notes'] ?? '');
    DateTime? selectedDate;
    if (p['issued_date'] != null && p['issued_date'].isNotEmpty) {
      try {
        final parts = p['issued_date'].split('-');
        if (parts.length == 3) {
          selectedDate = DateTime(int.parse(parts[0]), int.parse(parts[1]), int.parse(parts[2]));
        }
      } catch (e) {}
    }
    File? selectedImage;
    bool isSaving = false;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setStateDialog) {
            return AlertDialog(
              backgroundColor: Colors.white,
              surfaceTintColor: Colors.transparent,
              contentPadding: const EdgeInsets.all(0),
              titlePadding: const EdgeInsets.all(0),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              title: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.only(left: 20, right: 12, top: 16, bottom: 12),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text('Edit Prescription', style: TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF334155), fontSize: 18)),
                        IconButton(
                          icon: const Icon(Icons.close, color: Color(0xFF94A3B8)),
                          onPressed: isSaving ? null : () => Navigator.pop(context),
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(),
                          splashRadius: 24,
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 1, color: Color(0xFFF1F5F9), thickness: 1),
                ],
              ),
              content: SingleChildScrollView(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _buildSectionHeader('MEDICATION INFO'),
                      _buildDialogField('Diagnosis', diagnosisController, Icons.add, 'e.g. Upper Respiratory Tract...'),
                      _buildDialogField('Prescribed Medicine', medicineController, Icons.medication_outlined, 'e.g. Amoxicillin 500mg'),
                      
                      const SizedBox(height: 12),
                      _buildSectionHeader('SCHEDULE & DETAILS'),
                      _buildDialogField('Dosage Instruction', dosageController, Icons.access_time, 'e.g. 1 tablet 3x a day after meal'),
                      
                      // Date picker
                      const Text('Date Issued', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Color(0xFF0F172A))),
                      const SizedBox(height: 8),
                      InkWell(
                        onTap: () async {
                          final picked = await showDatePicker(
                            context: context,
                            initialDate: selectedDate ?? DateTime.now(),
                            firstDate: DateTime(2000),
                            lastDate: DateTime.now(),
                          );
                          if (picked != null) {
                            setStateDialog(() => selectedDate = picked);
                          }
                        },
                        child: Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                          decoration: BoxDecoration(
                            border: Border.all(color: const Color(0xFFE2E8F0)),
                            borderRadius: BorderRadius.circular(8),
                            color: const Color(0xFFF8FAFC),
                          ),
                          child: Row(
                            children: [
                              const Icon(Icons.calendar_today, color: Color(0xFF94A3B8), size: 18),
                              const SizedBox(width: 12),
                              Text(
                                selectedDate == null
                                    ? 'dd/mm/yyyy'
                                    : '${selectedDate!.day.toString().padLeft(2, '0')}/${selectedDate!.month.toString().padLeft(2, '0')}/${selectedDate!.year}',
                                style: TextStyle(
                                  color: selectedDate == null ? const Color(0xFF94A3B8) : const Color(0xFF0F172A),
                                  fontSize: 13,
                                ),
                              ),
                              const Spacer(),
                              const Icon(Icons.calendar_month_outlined, color: Color(0xFF0F172A), size: 18),
                            ],
                          ),
                        ),
                      ),
                      
                      const SizedBox(height: 24),
                      _buildSectionHeader('DOCUMENTATION'),
                      _buildDialogField('Notes', notesController, Icons.description_outlined, 'e.g. Complete 7-day course', maxLines: 3),
                      
                      // Prescription Image
                      const Text('Prescription Scan (Optional)', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Color(0xFF0F172A))),
                      const SizedBox(height: 8),
                      GestureDetector(
                        onTap: () async {
                          final picker = ImagePicker();
                          final picked = await picker.pickImage(source: ImageSource.gallery, imageQuality: 70);
                          if (picked != null) {
                            setStateDialog(() => selectedImage = File(picked.path));
                          }
                        },
                        child: CustomPaint(
                          painter: _DashedBorderPainter(color: const Color(0xFFCBD5E1), strokeWidth: 1.5, dashWidth: 6, dashSpace: 4),
                          child: Container(
                            width: double.infinity,
                            height: selectedImage != null ? 140 : 70,
                            padding: const EdgeInsets.all(4),
                            child: selectedImage != null
                                ? ClipRRect(
                                    borderRadius: BorderRadius.circular(8),
                                    child: Image.file(selectedImage!, fit: BoxFit.cover),
                                  )
                                : Center(
                                    child: (p['prescription_image'] != null && p['prescription_image'].isNotEmpty)
                                      ? Column(
                                          mainAxisAlignment: MainAxisAlignment.center,
                                          children: [
                                            const Icon(Icons.image_outlined, color: Color(0xFF3B82F6), size: 24),
                                            const SizedBox(height: 4),
                                            Text('Tap to replace image', style: TextStyle(color: Colors.blue.shade700, fontSize: 11, fontWeight: FontWeight.w500)),
                                          ],
                                        )
                                      : const Icon(Icons.image_outlined, color: Color(0xFF3B82F6), size: 28),
                                  ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              actionsPadding: const EdgeInsets.all(20),
              actions: [
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: isSaving ? null : () => Navigator.pop(context),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          side: const BorderSide(color: Color(0xFFE2E8F0)),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                          backgroundColor: Colors.white,
                        ),
                        child: const Text('Cancel', style: TextStyle(color: Color(0xFF475569), fontWeight: FontWeight.w600, fontSize: 14)),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: ElevatedButton(
                        onPressed: isSaving ? null : () async {
                          if (medicineController.text.trim().isEmpty) return;
                          setStateDialog(() => isSaving = true);
      
                          try {
                            String? uploadedFilename;
                            if (selectedImage != null) {
                              final imageRequest = http.MultipartRequest('POST', Uri.parse('$backendUrl/api/upload-prescription-image'));
                              imageRequest.files.add(await http.MultipartFile.fromPath('file', selectedImage!.path));
                              final imageRes = await imageRequest.send();
                              if (imageRes.statusCode == 200) {
                                final imageData = jsonDecode(await imageRes.stream.bytesToString());
                                uploadedFilename = imageData['filename'] ?? '';
                              }
                            }
      
                            final Map<String, dynamic> body = {
                              'diagnosis': diagnosisController.text.trim(),
                              'prescribed_medicine': medicineController.text.trim(),
                              'dosage_instruction': dosageController.text.trim(),
                              'notes': notesController.text.trim(),
                              'issued_date': selectedDate != null
                                  ? '${selectedDate!.year}-${selectedDate!.month.toString().padLeft(2, '0')}-${selectedDate!.day.toString().padLeft(2, '0')}'
                                  : null,
                            };
                            if (uploadedFilename != null) {
                              body['prescription_image'] = uploadedFilename;
                            }
      
                            final res = await http.put(
                              Uri.parse('$backendUrl/api/prescriptions/${p['prescription_id']}'),
                              headers: {'Content-Type': 'application/json'},
                              body: jsonEncode(body),
                            );
                            if (res.statusCode == 200 && mounted) {
                              Navigator.pop(context);
                              _fetchPrescriptions();
                              AppToast.showSuccess(
                                context,
                                title: 'Prescription Updated',
                                message: 'Prescription updated successfully!',
                              );
                            }
                          } catch (e) {
                            if (mounted) {
                              AppToast.showError(
                                context,
                                title: 'Update Failed',
                                message: 'Failed to update: $e',
                              );
                            }
                          } finally {
                            setStateDialog(() => isSaving = false);
                          }
                        },
                        style: ElevatedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          backgroundColor: const Color(0xFF2563EB), // Solid blue
                          foregroundColor: Colors.white,
                          elevation: 0,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            if (isSaving)
                              const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                            else
                              const Icon(Icons.check, size: 16, color: Colors.white),
                            const SizedBox(width: 6),
                            const Text('Save', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 14)),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildSectionHeader(String title) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Text(
        title,
        style: const TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          color: Color(0xFF94A3B8),
          letterSpacing: 1.2,
        ),
      ),
    );
  }

  Widget _buildDialogField(String label, TextEditingController ctrl, IconData icon, String hint, {int maxLines = 1}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Color(0xFF0F172A))),
          const SizedBox(height: 8),
          TextField(
            controller: ctrl,
            maxLines: maxLines,
            style: const TextStyle(fontSize: 13, color: Color(0xFF0F172A)),
            decoration: InputDecoration(
              hintText: hint,
              hintStyle: const TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
              prefixIcon: maxLines == 1 ? Icon(icon, size: 18, color: const Color(0xFF94A3B8)) : null,
              filled: true,
              fillColor: const Color(0xFFF8FAFC),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: const BorderSide(color: Color(0xFFE2E8F0))),
              enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: const BorderSide(color: Color(0xFFE2E8F0))),
              focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: const BorderSide(color: Color(0xFF3B82F6), width: 1.5)),
              contentPadding: EdgeInsets.symmetric(horizontal: maxLines == 1 ? 0 : 14, vertical: 12),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF5F8FC),
      appBar: AppBar(
        title: const Text('Doctor Prescriptions', style: TextStyle(fontWeight: FontWeight.w900, color: Color(0xFF0A2540))),
        backgroundColor: const Color(0xFFF5F8FC),
        elevation: 0,
        iconTheme: const IconThemeData(color: Color(0xFF0A2540)),
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _showAddPrescriptionDialog,
        backgroundColor: const Color(0xFF00875A),
        foregroundColor: Colors.white,
        icon: const Icon(Icons.add),
        label: const Text('Add Prescription', style: TextStyle(fontWeight: FontWeight.bold)),
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : _prescriptions.isEmpty
              ? Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.receipt_long_outlined, size: 72, color: Colors.grey.shade300),
                      const SizedBox(height: 16),
                      Text('No prescriptions added yet.', style: TextStyle(fontSize: 16, color: Colors.grey.shade500)),
                      const SizedBox(height: 8),
                      Text('Tap the button below to add one.', style: TextStyle(fontSize: 14, color: Colors.grey.shade400)),
                    ],
                  ),
                )
              : ResponsiveCenter(
                  maxWidth: 720,
                  child: ListView.builder(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 90),
                    itemCount: _prescriptions.length,
                    itemBuilder: (context, index) {
                    final p = _prescriptions[index];
                    return Container(
                      margin: const EdgeInsets.only(bottom: 16),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(16),
                        boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.04), blurRadius: 12, offset: const Offset(0, 4))],
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                            decoration: BoxDecoration(
                              color: Colors.teal.shade50,
                              borderRadius: const BorderRadius.only(topLeft: Radius.circular(16), topRight: Radius.circular(16)),
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Expanded(
                                  child: Row(
                                    children: [
                                      Icon(Icons.local_hospital_outlined, color: Colors.teal.shade700, size: 18),
                                      const SizedBox(width: 8),
                                      Expanded(
                                        child: Text(
                                          p['diagnosis'] ?? 'General Prescription',
                                          style: TextStyle(fontWeight: FontWeight.bold, color: Colors.teal.shade900, fontSize: 14),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                Row(
                                  children: [
                                    if (p['issued_date'] != null)
                                      Text(p['issued_date'], style: TextStyle(fontSize: 11, color: Colors.teal.shade600, fontWeight: FontWeight.w500)),
                                    const SizedBox(width: 8),
                                    InkWell(
                                      onTap: () => _showEditPrescriptionDialog(p),
                                      child: Icon(Icons.edit, size: 18, color: Colors.teal.shade700),
                                    ),
                                    const SizedBox(width: 12),
                                    InkWell(
                                      onTap: () => _deletePrescription(p['prescription_id']),
                                      child: const Icon(Icons.delete_outline, size: 18, color: Colors.red),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.all(16),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                _buildPrescriptionRow(Icons.medication_outlined, 'Medicine', p['prescribed_medicine'] ?? '-'),
                                const SizedBox(height: 10),
                                _buildPrescriptionRow(Icons.timer_outlined, 'Dosage', p['dosage_instruction'] ?? '-'),
                                if ((p['notes'] ?? '').isNotEmpty) ...[
                                  const SizedBox(height: 10),
                                  _buildPrescriptionRow(Icons.notes_outlined, 'Notes', p['notes']),
                                ],
                                // Show image if available
                                if ((p['prescription_image'] ?? '').isNotEmpty) ...[  
                                  const SizedBox(height: 14),
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(10),
                                    child: Image.network(
                                      '$backendUrl/api/prescription-image/${p['prescription_image']}',
                                      height: 160,
                                      width: double.infinity,
                                      fit: BoxFit.cover,
                                      errorBuilder: (_, __, ___) => Container(
                                        height: 60,
                                        decoration: BoxDecoration(color: Colors.grey.shade100, borderRadius: BorderRadius.circular(10)),
                                        child: Center(
                                          child: Column(
                                            mainAxisAlignment: MainAxisAlignment.center,
                                            children: [
                                              Icon(Icons.broken_image_outlined, color: Colors.grey.shade400, size: 28),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
    );
  }

  Widget _buildPrescriptionRow(IconData icon, String label, String value) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 18, color: Colors.grey.shade500),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, style: TextStyle(fontSize: 11, color: Colors.grey.shade500, fontWeight: FontWeight.w600)),
              const SizedBox(height: 2),
              Text(value, style: const TextStyle(fontSize: 14, color: Color(0xFF0A2540), fontWeight: FontWeight.w500)),
            ],
          ),
        ),
      ],
    );
  }
}

class _DashedBorderPainter extends CustomPainter {
  final Color color;
  final double strokeWidth;
  final double dashWidth;
  final double dashSpace;

  _DashedBorderPainter({
    this.color = Colors.grey,
    this.strokeWidth = 1.5,
    this.dashWidth = 6.0,
    this.dashSpace = 4.0,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke;

    final path = Path()
      ..addRRect(RRect.fromRectAndRadius(Rect.fromLTWH(0, 0, size.width, size.height), const Radius.circular(12)));
    
    PathMetrics pathMetrics = path.computeMetrics();
    for (PathMetric pathMetric in pathMetrics) {
      double distance = 0.0;
      while (distance < pathMetric.length) {
        final length = distance + dashWidth < pathMetric.length ? dashWidth : pathMetric.length - distance;
        canvas.drawPath(
          pathMetric.extractPath(distance, distance + length),
          paint,
        );
        distance += dashWidth + dashSpace;
      }
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
