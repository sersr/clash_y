part of '_g.dart';

@JsonSerializable(explicitToJson: true)
class WindowRect {
  const WindowRect({this.dx = 0, this.dy = 0, this.width = 0, this.height = 0});
  final double dx;
  final double dy;
  final double width;
  final double height;

  static const WindowRect zero = .new();

  Size get size => .new(width, height);

  Size getConstraintSize(BoxConstraints constraints) {
    return constraints.constrain(size);
  }

  factory WindowRect.fromJson(Map<String, dynamic> json) =>
      _$WindowRectFromJson(json);
  Map<String, dynamic> toJson() => _$WindowRectToJson(this);

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    if (runtimeType != other.runtimeType) {
      return false;
    }
    return other is WindowRect &&
        other.dx == dx &&
        other.dy == dy &&
        other.width == width &&
        other.height == height;
  }

  @override
  int get hashCode => Object.hash(dx, dy, width, height);
}
