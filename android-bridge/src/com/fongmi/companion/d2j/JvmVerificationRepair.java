package com.fongmi.companion.d2j;

import org.objectweb.asm.ClassReader;
import org.objectweb.asm.ClassWriter;
import org.objectweb.asm.Opcodes;
import org.objectweb.asm.Type;
import org.objectweb.asm.tree.*;
import org.objectweb.asm.tree.analysis.*;

import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.util.*;
import java.util.zip.*;

/** DEX 后处理末端：恢复真实分配类型的构造调用，并按运行期类型层次生成校验帧。 */
final class JvmVerificationRepair {
    private final Map<String, ClassNode> nodes = new LinkedHashMap<>();
    private final Map<String, byte[]> entries = new LinkedHashMap<>();
    private final Map<String, ClassNode> host = new HashMap<>();
    private final Set<String> payloadFirst;
    private final ClassLoader resolver;
    private int repairedCalls;
    private int addedConstructors;
    private int widenedConstructors;
    private int skippedCalls;
    private int skippedFrameClasses;
    private int stubbedEmptyMethods;
    private int movedInitialValues;
    private int droppedInitialValues;

    private JvmVerificationRepair(Set<String> payloadFirst, ClassLoader resolver) {
        this.payloadFirst = Set.copyOf(payloadFirst);
        this.resolver = resolver;
    }

    static void finish(File converted, Set<String> payloadFirst, ClassLoader resolver) throws IOException {
        JvmVerificationRepair repair = new JvmVerificationRepair(payloadFirst, resolver);
        repair.read(converted);
        repair.stubEmptyMethods();
        repair.repairConstructors();
        repair.repairStaticInitialValues();
        repair.write(converted.toPath());
        System.out.println("[DexVerification] 重建栈帧 " + repair.nodes.size()
                + " 类（跳过 " + repair.skippedFrameClasses + " 类），恢复构造调用 " + repair.repairedCalls
                + " 处（跳过 " + repair.skippedCalls + " 处），按需构造转发 "
                + repair.addedConstructors + " 处，放宽私有构造 " + repair.widenedConstructors
                + " 处，补齐空方法体 " + repair.stubbedEmptyMethods + " 处，静态初值移入 <clinit> "
                + repair.movedInitialValues + " 处（丢弃类型不符 " + repair.droppedInitialValues + " 处）");
    }

    private void read(File jar) throws IOException {
        try (ZipFile zip = new ZipFile(jar)) {
            var all = zip.entries();
            while (all.hasMoreElements()) {
                ZipEntry entry = all.nextElement();
                byte[] data;
                try (InputStream in = zip.getInputStream(entry)) { data = in.readAllBytes(); }
                if (entries.put(entry.getName(), data) != null)
                    throw new IOException("Duplicate converted entry: " + entry.getName());
                if (entry.getName().endsWith(".class")) {
                    ClassNode node = new ClassNode();
                    new ClassReader(data).accept(node, ClassReader.SKIP_FRAMES);
                    nodes.put(node.name, node);
                }
            }
        }
    }

    /** dex2jar 因 MethodTooLargeException 等原因跳过方法体时会留下无 Code 属性的非抽象方法，JVM 加载即抛 ClassFormatError。 */
    private void stubEmptyMethods() {
        for (ClassNode node : nodes.values()) {
            for (MethodNode method : node.methods) {
                if ((method.access & (Opcodes.ACC_ABSTRACT | Opcodes.ACC_NATIVE)) != 0) continue;
                if (method.instructions != null && method.instructions.size() > 0) continue;
                String msg = "d2j: unsupported method body " + node.name + "." + method.name + method.desc;
                method.instructions = new InsnList();
                method.instructions.add(new TypeInsnNode(Opcodes.NEW, "java/lang/UnsupportedOperationException"));
                method.instructions.add(new InsnNode(Opcodes.DUP));
                method.instructions.add(new LdcInsnNode(msg));
                method.instructions.add(new MethodInsnNode(Opcodes.INVOKESPECIAL,
                        "java/lang/UnsupportedOperationException", "<init>", "(Ljava/lang/String;)V", false));
                method.instructions.add(new InsnNode(Opcodes.ATHROW));
                if (method.tryCatchBlocks != null) method.tryCatchBlocks.clear();
                if (method.localVariables != null) method.localVariables.clear();
                method.maxStack = 3;
                method.maxLocals = Math.max(1, Type.getArgumentsAndReturnSizes(method.desc) >> 2);
                stubbedEmptyMethods++;
                System.err.println("[DexVerification] 补齐空方法体桩: " + node.name + "." + method.name + method.desc);
            }
        }
    }

    /**
     * ART 允许任何引用类型的静态字段带 String / Class 初值（dex_file_verifier 的 CheckStaticFieldTypes
     * 只要求字段是引用类型），dex2jar 原样写成 ConstantValue；HotSpot 只接受 String 字段配 String 常量，
     * 其余在加载时抛 ClassFormatError（"Bad string initial value"），整个类连同所在站点不可用。
     * 值能赋给字段类型的，改为 {@code <clinit>} 开头的 ldc + putstatic，赋值时机与 ART 相同（先于类初始化代码）；
     * 赋不进去的（如 HashMap 字段配 ""）在 JVM 上无法表示，去掉初值，字段从 null 开始。
     * 基本类型字段与初值类型不一致的 dex 在 ART 校验阶段即被拒，不会到这里。
     */
    private void repairStaticInitialValues() {
        for (ClassNode node : nodes.values()) {
            InsnList moved = new InsnList();
            for (FieldNode field : node.fields) {
                if ((field.access & Opcodes.ACC_STATIC) == 0 || field.value == null) continue;
                boolean reference = field.desc.startsWith("L") || field.desc.startsWith("[");
                if (!reference || field.desc.equals("Ljava/lang/String;") && field.value instanceof String) continue;
                Object value = field.value;
                field.value = null;
                String valueType = value instanceof String ? "java/lang/String" : "java/lang/Class";
                String fieldType = Type.getType(field.desc).getInternalName();
                boolean assignable;
                try { assignable = isAssignable(fieldType, valueType); }
                catch (IOException e) { assignable = false; }
                if (!assignable) {
                    droppedInitialValues++;
                    System.err.println("[DexVerification] 丢弃类型不符的静态初值 " + node.name + "." + field.name
                            + " " + field.desc + " = " + valueType);
                    continue;
                }
                moved.add(new LdcInsnNode(value));
                moved.add(new FieldInsnNode(Opcodes.PUTSTATIC, node.name, field.name, field.desc));
                movedInitialValues++;
            }
            if (moved.size() == 0) continue;
            MethodNode clinit = node.methods.stream().filter(m -> m.name.equals("<clinit>")).findFirst().orElse(null);
            if (clinit == null) {
                clinit = new MethodNode(Opcodes.ACC_STATIC, "<clinit>", "()V", null, null);
                clinit.instructions.add(new InsnNode(Opcodes.RETURN));
                node.methods.add(clinit);
            }
            clinit.instructions.insert(moved);
        }
    }

    /** SourceInterpreter 的复制操作保留原始 NEW；不以指令邻接关系猜测构造接收者。 */
    private void repairConstructors() throws IOException {
        for (ClassNode node : nodes.values()) {
            for (MethodNode method : new ArrayList<>(node.methods)) {
                if ((method.access & (Opcodes.ACC_ABSTRACT | Opcodes.ACC_NATIVE)) != 0) continue;
                AbstractInsnNode self = new VarInsnNode(Opcodes.ALOAD, 0);
                SourceInterpreter interpreter = new SourceInterpreter(Opcodes.ASM9) {
                    @Override public SourceValue copyOperation(AbstractInsnNode insn, SourceValue value) {
                        return value;
                    }
                    @Override public SourceValue newParameterValue(boolean instance, int local, Type type) {
                        return instance && local == 0 ? new SourceValue(1, self)
                                : super.newParameterValue(instance, local, type);
                    }
                };
                Frame<SourceValue>[] frames;
                try { frames = new Analyzer<>(interpreter).analyze(node.name, method); }
                catch (AnalyzerException e) {
                    skippedCalls++;
                    System.err.println("[DexVerification] 跳过无法分析的方法 " + node.name + "." + method.name + method.desc + ": " + e.getMessage());
                    continue;
                }
                AbstractInsnNode[] code = method.instructions.toArray();
                for (int i = 0; i < code.length; i++) {
                    if (!(code[i] instanceof MethodInsnNode call) || call.getOpcode() != Opcodes.INVOKESPECIAL
                            || !call.name.equals("<init>") || frames[i] == null) continue;
                    int slot = frames[i].getStackSize() - Type.getArgumentTypes(call.desc).length - 1;
                    if (slot < 0) {
                        skippedCalls++;
                        continue;
                    }
                    SourceValue receiver = frames[i].getStack(slot);
                    if (receiver.insns.size() != 1) continue;
                    AbstractInsnNode origin = receiver.insns.iterator().next();
                    String target = null;
                    if (origin instanceof TypeInsnNode allocation && origin.getOpcode() == Opcodes.NEW) {
                        if (!allocation.desc.equals(call.owner)) target = allocation.desc;
                    } else if (origin == self && method.name.equals("<init>")
                            && !call.owner.equals(node.name) && !call.owner.equals(node.superName)) {
                        target = node.superName;
                    }
                    if (target == null) continue;
                    try {
                        if (!isAssignable(call.owner, target)) {
                            skippedCalls++;
                            System.err.println("[DexVerification] 跳过未证明的构造归属 " + node.name + "." + method.name + ": " + target + " -> " + call.owner + call.desc);
                            continue;
                        }
                        ensureConstructor(target, call.desc, new HashSet<>());
                        call.owner = target;
                        repairedCalls++;
                    } catch (IOException e) {
                        skippedCalls++;
                        System.err.println("[DexVerification] 跳过构造修复 " + node.name + "." + method.name + " (" + target + call.desc + "): " + e.getMessage());
                    }
                }
            }
        }
    }

    private void ensureConstructor(String type, String descriptor, Set<String> active) throws IOException {
        if (!active.add(type)) throw new IOException("Cyclic constructor hierarchy: " + type);
        ClassNode node = hierarchy(type);
        for (MethodNode method : node.methods)
            if (method.name.equals("<init>") && method.desc.equals(descriptor)) return;
        if (node != nodes.get(type) || node.superName == null || (node.access & Opcodes.ACC_INTERFACE) != 0)
            throw new IOException("Missing parent constructor: " + type + descriptor);
        ensureConstructor(node.superName, descriptor, active);
        ClassNode parent = hierarchy(node.superName);
        MethodNode parentCtor = parent.methods.stream().filter(m -> m.name.equals("<init>") && m.desc.equals(descriptor))
                .findFirst().orElseThrow();
        if ((parentCtor.access & Opcodes.ACC_PRIVATE) != 0) {
            if (parent == nodes.get(node.superName)) {
                parentCtor.access = (parentCtor.access & ~Opcodes.ACC_PRIVATE) | Opcodes.ACC_PROTECTED;
                widenedConstructors++;
            } else {
                throw new IOException("Inaccessible parent constructor: " + node.superName + descriptor);
            }
        }
        MethodNode ctor = new MethodNode(Opcodes.ACC_PUBLIC, "<init>", descriptor, null, null);
        ctor.instructions.add(new VarInsnNode(Opcodes.ALOAD, 0));
        int local = 1;
        for (Type parameter : Type.getArgumentTypes(descriptor)) {
            ctor.instructions.add(new VarInsnNode(parameter.getOpcode(Opcodes.ILOAD), local));
            local += parameter.getSize();
        }
        ctor.instructions.add(new MethodInsnNode(Opcodes.INVOKESPECIAL, node.superName, "<init>", descriptor, false));
        ctor.instructions.add(new InsnNode(Opcodes.RETURN));
        ctor.maxLocals = local;
        ctor.maxStack = local;
        node.methods.add(ctor);
        addedConstructors++;
    }

    /**
     * 两类写法从 class 版本 52 起才合法：以接口为目标的 invokestatic / invokespecial，
     * 以及接口里带方法体的方法（默认、静态、私有、桥接）。ART 都接受，dex2jar 却写出更低的版本号，
     * HotSpot 加载时整类抛 ClassFormatError（protobuf MessageOrBuilder 的桥接方法 0x1041）。
     */
    private static void alignJava8Version(ClassNode node) {
        if ((node.version & 0xffff) >= Opcodes.V1_8) return;
        if ((node.access & Opcodes.ACC_INTERFACE) != 0) {
            for (MethodNode method : node.methods) {
                if ((method.access & Opcodes.ACC_ABSTRACT) == 0 && !method.name.equals("<clinit>")) {
                    node.version = Opcodes.V1_8;
                    return;
                }
            }
        }
        for (MethodNode method : node.methods) {
            for (AbstractInsnNode insn : method.instructions) {
                if (insn instanceof MethodInsnNode call && call.itf &&
                        (call.getOpcode() == Opcodes.INVOKESTATIC || call.getOpcode() == Opcodes.INVOKESPECIAL)) {
                    node.version = Opcodes.V1_8;
                    return;
                }
            }
        }
    }

    private void write(Path destination) throws IOException {
        Path pending = destination.resolveSibling(destination.getFileName() + ".verify.tmp");
        try {
            try (ZipOutputStream out = new ZipOutputStream(Files.newOutputStream(pending))) {
                for (var entry : entries.entrySet()) {
                    byte[] data = entry.getValue();
                    if (entry.getKey().endsWith(".class")) {
                        ClassNode node = nodes.get(entry.getKey().substring(0, entry.getKey().length() - 6));
                        alignJava8Version(node);
                        ClassWriter writer = new ClassWriter(ClassWriter.COMPUTE_FRAMES) {
                            @Override protected String getCommonSuperClass(String a, String b) {
                                try { return commonSuper(a, b); }
                                catch (IOException e) { throw new IllegalStateException("Cannot resolve frame types " + a + ", " + b, e); }
                            }
                        };
                        try { node.accept(writer); data = writer.toByteArray(); }
                        catch (RuntimeException e) {
                            skippedFrameClasses++;
                            System.err.println("[DexVerification] 跳过栈帧重建 " + node.name + ": " + e.getMessage());
                        }
                    }
                    out.putNextEntry(new ZipEntry(entry.getKey()));
                    out.write(data);
                    out.closeEntry();
                }
            }
            Files.move(pending, destination, StandardCopyOption.REPLACE_EXISTING);
        } finally { Files.deleteIfExists(pending); }
    }

    /** 父加载器资源只读解析，不装载或初始化载荷；例外集由真实 PayloadClassLoader 提供。 */
    private ClassNode hierarchy(String name) throws IOException {
        ClassNode own = nodes.get(name);
        if (own != null && isPayloadFirst(name)) return own;
        if (!host.containsKey(name)) {
            try (InputStream in = resolver.getResourceAsStream(name + ".class")) {
                if (in == null) host.put(name, null);
                else {
                    ClassNode node = new ClassNode();
                    new ClassReader(in).accept(node, ClassReader.SKIP_CODE | ClassReader.SKIP_DEBUG | ClassReader.SKIP_FRAMES);
                    host.put(name, node);
                }
            }
        }
        ClassNode node = host.get(name);
        if (node != null) return node;
        if (own != null) return own;
        throw new IOException("Missing frame hierarchy: " + name);
    }

    /** 键与 PayloadClassLoader.scan 一致：spider 替身是简单类名，bean / net / utils 辅助类是点分全名；内部类随外层类。 */
    private boolean isPayloadFirst(String name) {
        int nested = name.indexOf('$');
        String outer = nested < 0 ? name : name.substring(0, nested);
        if (payloadFirst.contains(outer.replace('/', '.'))) return true;
        String prefix = "com/github/catvod/spider/";
        if (!outer.startsWith(prefix)) return false;
        String simple = outer.substring(prefix.length());
        return !simple.contains("/") && payloadFirst.contains(simple);
    }

    private boolean isAssignable(String target, String source) throws IOException {
        if (target.equals(source) || target.equals("java/lang/Object")) return true;
        if (source.startsWith("[")) {
            if (target.equals("java/lang/Cloneable") || target.equals("java/io/Serializable")) return true;
            if (!target.startsWith("[")) return false;
            String a = component(target), b = component(source);
            return reference(a) && reference(b) ? isAssignable(a, b) : a.equals(b);
        }
        if (target.startsWith("[")) return false;
        Set<String> seen = new HashSet<>();
        Deque<String> pending = new ArrayDeque<>();
        pending.add(source);
        while (!pending.isEmpty()) {
            String type = pending.removeFirst();
            if (target.equals(type)) return true;
            if (!seen.add(type)) continue;
            ClassNode node = hierarchy(type);
            if (node.superName != null) pending.addLast(node.superName);
            pending.addAll(node.interfaces);
        }
        return false;
    }

    private String commonSuper(String a, String b) throws IOException {
        // StackMapTable 的合并类型可以安全退到 Object：这里的两个引用类型
        // 可能来自载荷自带但未随 companion 打包的可选库（例如 Sardine 的
        // DavResource）。构造器重写仍走 isAssignable 的严格路径，不在此处放宽。
        try {
            if (isAssignable(a, b)) return a;
            if (isAssignable(b, a)) return b;
        } catch (IOException missingType) {
            return "java/lang/Object";
        }
        if (a.startsWith("[") && b.startsWith("[")) {
            String ac = component(a), bc = component(b);
            if (reference(ac) && reference(bc)) return arrayOf(commonSuper(ac, bc));
            return "java/lang/Object";
        }
        if (a.startsWith("[") || b.startsWith("[")) return "java/lang/Object";
        ClassNode left;
        ClassNode right;
        try {
            left = hierarchy(a);
            right = hierarchy(b);
        } catch (IOException missingType) {
            return "java/lang/Object";
        }
        if ((left.access & Opcodes.ACC_INTERFACE) != 0 || (right.access & Opcodes.ACC_INTERFACE) != 0)
            return "java/lang/Object";
        String type = left.superName;
        Set<String> seen = new HashSet<>();
        while (type != null && seen.add(type)) {
            try {
                if (isAssignable(type, b)) return type;
                type = hierarchy(type).superName;
            } catch (IOException missingType) {
                return "java/lang/Object";
            }
        }
        throw new IOException("No common frame superclass: " + a + ", " + b);
    }

    private static boolean reference(String type) { return type.length() > 1; }
    private static String component(String array) {
        String element = array.substring(1);
        return element.startsWith("L") ? element.substring(1, element.length() - 1) : element;
    }
    private static String arrayOf(String component) {
        return component.startsWith("[") ? "[" + component : "[L" + component + ";";
    }
}

