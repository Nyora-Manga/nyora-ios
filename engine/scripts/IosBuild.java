import com.gluonhq.substrate.SubstrateDispatcher;
import com.gluonhq.substrate.ProjectConfiguration;
import com.gluonhq.substrate.Constants;
import com.gluonhq.substrate.model.Triplet;
import java.nio.file.*;
import java.lang.reflect.*;

/**
 * Drives Gluon Substrate to cross-compile the Nyora engine to an iOS shared library.
 *
 * Substrate is app-oriented (its CLI main builds an app), but it exposes nativeCompile() +
 * nativeSharedLibrary(). We construct an iOS ProjectConfiguration, flip the internal
 * sharedLibrary flag, then compile + link a shared lib. Substrate downloads the iOS static
 * JDK SDK + sysroot on first run.
 *
 * Run: java -Dimagecp=<engine-cp> -Dgraalvm=<gluon-22.1> -Dbuildroot=<dir>
 *            [-DtargetProfile=IOS|IOS_SIM] -cp <substrate-cp> IosBuild
 */
public class IosBuild {
    public static void main(String[] args) throws Exception {
        String graalvm = req("graalvm");
        String imagecp = req("imagecp");   // the engine classpath (2nd ctor arg is classpath)
        String profile = System.getProperty("targetProfile", "IOS");
        Path buildRoot = Paths.get(System.getProperty("buildroot", "build/ios-substrate"));
        Files.createDirectories(buildRoot);

        Constants.Profile p = Constants.Profile.valueOf(profile);
        // ProjectConfiguration(mainClassName, classpath)
        ProjectConfiguration config = new ProjectConfiguration("com.nyora.ios.engine.NyoraNativeEntry", imagecp);
        config.setAppName("nyoraengine");
        config.setAppId("com.nyora.ios.engine.nyoraengine");
        config.setGraalPath(Paths.get(graalvm));
        config.setTarget(new Triplet(p));
        config.setVerbose(true);

        SubstrateDispatcher dispatcher = new SubstrateDispatcher(buildRoot, config);

        // Flip the internal sharedLibrary flag so nativeCompile passes --shared to native-image.
        Field cf = SubstrateDispatcher.class.getDeclaredField("config");
        cf.setAccessible(true);
        Object internal = cf.get(dispatcher);
        internal.getClass().getMethod("setSharedLibrary", boolean.class).invoke(internal, true);

        System.out.println(">>> nativeCompile (iOS " + profile + ") …");
        boolean compiled = dispatcher.nativeCompile();
        System.out.println(">>> nativeCompile = " + compiled);
        if (!compiled) { System.exit(2); }

        System.out.println(">>> nativeSharedLibrary …");
        boolean linked = dispatcher.nativeSharedLibrary();
        System.out.println(">>> nativeSharedLibrary = " + linked);
        System.exit(linked ? 0 : 3);
    }

    private static String req(String key) {
        String v = System.getProperty(key);
        if (v == null || v.isEmpty()) throw new IllegalStateException("Missing -D" + key);
        return v;
    }
}
