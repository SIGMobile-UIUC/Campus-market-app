import { router, Stack } from "expo-router";
import { ChevronLeft } from "lucide-react-native";
import { Platform, Pressable } from "react-native";

import { useTheme } from "@/ui/theme";

// The sell editors use a native header with a back button (the onboarding steps do not). Each editor
// is the first screen of this nested stack, and iOS only draws its own back button over a previous
// screen in the same stack, so iOS gets one here; Android already shows it.
export default function PostLayout() {
  const { colors } = useTheme();
  return (
    <Stack
      screenOptions={{
        headerShown: true,
        headerStyle: { backgroundColor: colors.bg },
        headerTintColor: colors.ink,
        headerShadowVisible: false,
        contentStyle: { backgroundColor: colors.bg },
        headerLeft:
          Platform.OS === "ios"
            ? () => (
                <Pressable
                  accessibilityRole="button"
                  accessibilityLabel="Back"
                  onPress={() => router.back()}
                  hitSlop={12}
                >
                  <ChevronLeft size={28} color={colors.ink} />
                </Pressable>
              )
            : undefined,
      }}
    />
  );
}
