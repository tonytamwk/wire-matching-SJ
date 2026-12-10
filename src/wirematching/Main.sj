package wirematching;

public class Main {
    public static void main(String[] args) {
        if (args.length < 1) {
            System.out.println("usage: wirematching pingpong|mixed [ops]");
            System.exit(2);
        }
        String cmd = args[0];
        if (cmd.equals("pingpong")) {
            Bench.pingpong(args.length > 1 ? Long.parseLong(args[1]) : 40000000L);
        } else if (cmd.equals("mixed")) {
            Bench.mixed(args.length > 1 ? Long.parseLong(args[1]) : 20000000L);
        } else {
            System.out.println("unknown command: " + cmd);
            System.exit(2);
        }
    }
}
