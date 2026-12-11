import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:ovoride_driver/core/utils/dimensions.dart';
import 'package:ovoride_driver/core/utils/my_color.dart';
import 'package:ovoride_driver/core/utils/style.dart';
import 'package:ovoride_driver/data/controller/ride/ride_details/ride_details_controller.dart';
import 'package:ovoride_driver/data/model/global/ride/ride_model.dart';
import 'package:ovoride_driver/presentation/components/annotated_region/annotated_region_widget.dart';
import 'package:ovoride_driver/presentation/components/bottom-sheet/bottom_sheet_header_row.dart';
import 'package:ovoride_driver/presentation/components/buttons/rounded_button.dart';
import 'package:ovoride_driver/presentation/components/divider/custom_spacer.dart';
import 'package:ovoride_driver/presentation/components/snack_bar/show_custom_snackbar.dart';
import 'package:ovoride_driver/presentation/components/text/header_text.dart';

class PickUpRiderBottomSheet extends StatefulWidget {
  final RideModel ride;
  const PickUpRiderBottomSheet({super.key, required this.ride});
  @override
  State<PickUpRiderBottomSheet> createState() => _PickUpState();
}

class _PickUpState extends State<PickUpRiderBottomSheet> {
  String digits = '';

  @override
  Widget build(BuildContext context) {
    return GetBuilder<RideDetailsController>(
      builder: (controller) {
        return AnnotatedRegionWidget(
          child: Container(
            color: MyColor.colorWhite,
            padding: const EdgeInsets.symmetric(horizontal: Dimensions.space10),
            child: Column(
              children: [
                const BottomSheetHeaderRow(),
                HeaderText(
                  text: 'أدخل رمز بدء الرحلة',
                  style: boldLarge.copyWith(
                    color: MyColor.getRideTitleColor(),
                    fontWeight: FontWeight.bold,
                    fontSize: Dimensions.fontOverLarge,
                  ),
                ),
                spaceDown(Dimensions.space15),
                Column(
                  children: [
                    spaceDown(Dimensions.space15),
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: Dimensions.space10,
                      ),
                      child: Stack(alignment: Alignment.center, children: [
                        Row(mainAxisAlignment: MainAxisAlignment.center, textDirection: TextDirection.rtl,
                          children: List.generate(4, (i) => Container(
                            width: 46, height: 50, alignment: Alignment.center,
                            margin: const EdgeInsets.symmetric(horizontal: 4),
                            decoration: BoxDecoration(color: MyColor.textFieldBgColor,
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: i == digits.length ? MyColor.primaryColor : Colors.transparent)),
                            child: Text(i < digits.length ? digits[i] : '', style: boldLarge),
                          )),
                        ),
                        SizedBox(width: 218, height: 52, child: TextField(
                          autofocus: true, keyboardType: TextInputType.number,
                          textDirection: TextDirection.rtl, showCursor: false,
                          style: const TextStyle(color: Colors.transparent),
                          decoration: const InputDecoration(border: InputBorder.none,
                            semanticCounterText: '', hintText: ''),
                          inputFormatters: [
                            TextInputFormatter.withFunction((old, value) {
                              final normalized = String.fromCharCodes(value.text.runes.map((r) =>
                                r >= 0x660 && r <= 0x669 ? r - 0x660 + 48 :
                                r >= 0x6f0 && r <= 0x6f9 ? r - 0x6f0 + 48 : r));
                              return value.copyWith(text: normalized);
                            }),
                            FilteringTextInputFormatter.digitsOnly,
                            LengthLimitingTextInputFormatter(4),
                          ],
                          onChanged: (value) => setState(() => digits = value),
                        )),
                      ]),
                    ),
                    spaceDown(Dimensions.space20),
                    RoundedButton(
                      text: 'تأكيد',
                      isLoading: controller.isStartBtnLoading,
                      textStyle: boldDefault.copyWith(
                        color: MyColor.colorWhite,
                        fontSize: Dimensions.fontLarge,
                      ),
                      press: () async {
                        if (controller.isStartBtnLoading) return;
                        if (digits.length != 4) {
                          CustomSnackBar.error(errorList: ['أدخل الأرقام الأربعة التي تظهر عند الزبون']);
                          return;
                        }
                        controller.otpController.text = digits;
                        final started = await controller.startRide(widget.ride.id ?? '-1');
                        if (started && context.mounted && ModalRoute.of(context)?.isCurrent == true) {
                          Navigator.of(context).pop();
                        }
                      },
                      isOutlined: false,
                    ),
                    spaceDown(Dimensions.space20),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
