import 'package:toastification/toastification.dart';
import 'dart:collection';

import 'package:get/get.dart';
import 'package:ovoride_driver/core/helper/string_format_helper.dart';
import 'package:ovoride_driver/data/controller/dashboard/dashboard_controller.dart';
import 'package:ovoride_driver/data/model/global/ride/ride_model.dart';
import 'package:ovoride_driver/presentation/components/dialog/custom_new_ride_dialog.dart';

class RideQueueManager extends GetxController {
  // Queue to store pending rides
  final Queue<RideQueueItem> _rideQueue = Queue<RideQueueItem>();

  // Flag to check if a dialog is currently showing
  ToastificationItem? _toast;
  RideQueueItem? _showing;

  void withdraw(String id) {
    _rideQueue.removeWhere((item) => item.ride.id == id);
    final item = _showing;
    if (item == null || item.ride.id != id) return;
    final toast = _toast;
    _onDialogDismissed(item);
    if (toast != null) toastification.dismissById(toast.id);
  }

  // Add ride to queue
  void addRideToQueue(RideQueueItem item) {
    if (item.dashboardController.isWithdrawn(item.ride.id) ||
        _rideQueue.any((queued) => queued.ride.id == item.ride.id)) return;
    _rideQueue.add(item);
    printX("Ride added to queue id: ${item.ride.id} . Queue size: ${_rideQueue.length} ");

    // If no dialog is showing, show the next one
    if (_showing == null) {
      _showNextRide();
    }
  }

  // Show next ride from queue
  void _showNextRide() {
    if (_rideQueue.isEmpty || _showing != null) {
      return;
    }

    final rideItem = _rideQueue.first;

    _showing = rideItem;
    _toast = CustomNewRideDialog.newRide(
      ride: rideItem.ride,
      currency: rideItem.currency,
      currencySym: rideItem.currencySym,
      dashboardController: rideItem.dashboardController,
      onBidClick: () async {
        _onDialogDismissed(rideItem);
      },
      onCancel: () {
        _onDialogDismissed(rideItem);
      },
      onDispose: () {
        _onDialogDismissed(rideItem);
      },
    );
  }

  // Handle dialog dismissal
  void _onDialogDismissed(RideQueueItem item) {
    if (!identical(_showing, item)) return;
    _rideQueue.remove(item);
    _showing = null;
    _toast = null;

    // Show next ride after 2 seconds if queue is not empty
    if (_rideQueue.isNotEmpty) {
      Future.delayed(const Duration(seconds: 2), () {
        _showNextRide();
      });
    }
  }

  // Clear all pending rides
  void clearQueue() {
    _rideQueue.clear();
    printX("Queue cleared");
  }

  // Get queue size
  int get queueSize => _rideQueue.length;
}

// Model to hold ride queue item data
class RideQueueItem {
  final RideModel ride;
  final String currency;
  final String currencySym;
  final DashBoardController dashboardController;

  RideQueueItem({
    required this.ride,
    required this.currency,
    required this.currencySym,
    required this.dashboardController,
  });
}
